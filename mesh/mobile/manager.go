package mobile

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/google/uuid"
	"golang.org/x/crypto/ssh"

	"sshmon/mesh/conn"
	"sshmon/mesh/netd"
	"sshmon/mesh/proto"
	"sshmon/mesh/sshcore"
)

// promptHostKeyView preserves the legacy JSON wire shape of CollectorPollResponse.Prompt
// and TerminalMetaEvent.Prompt for existing Swift callers until P1-05.
type promptHostKeyView struct {
	ScopeKey            string `json:"scopeKey"`
	Target              string `json:"target"`
	KeyType             string `json:"keyType"`
	Fingerprint         string `json:"fingerprint"`
	IsJumpHost          bool   `json:"isJumpHost"`
	Changed             bool   `json:"changed"`
	PreviousKeyType     string `json:"previousKeyType,omitempty"`
	PreviousFingerprint string `json:"previousFingerprint,omitempty"`
}

type PromptEvent struct {
	ID    string            `json:"id"`
	Check promptHostKeyView `json:"check"`
}

// CollectorStartRequest configures either an SSH collector (direct/jump/mesh_subnet) or a Mesh PEER_METRICS stream.
type CollectorStartRequest struct {
	Transport             string                     `json:"transport,omitempty"`
	SSH                   SSHConnectConfig           `json:"ssh,omitempty"`
	Connection            *sshcore.ConnectionRequest `json:"connection,omitempty"`
	PeerNodeID            string                     `json:"peerNodeId,omitempty"`
	IsPeerSelfHost        bool                       `json:"isPeerSelfHost,omitempty"`
	Script                string                     `json:"script,omitempty"`
	Basic                 string                     `json:"basicScript,omitempty"`
	Slow                  string                     `json:"slowScript,omitempty"`
	DetailInitiallyActive *bool                      `json:"detailInitiallyActive,omitempty"`
	PromptSessionID       string                     `json:"promptSessionId,omitempty"`
	SessionID             string                     `json:"sessionId,omitempty"`
	TimeoutSeconds        int                        `json:"timeoutSeconds,omitempty"`
}

type CollectorPollResponse struct {
	State  string       `json:"state"` // "connecting", "prompt", "streaming", "stopped", "error"
	Lines  []string     `json:"lines,omitempty"`
	Prompt *PromptEvent `json:"prompt,omitempty"`
	Error  string       `json:"error,omitempty"`
}

type collectorSession struct {
	ctx    context.Context
	cancel context.CancelFunc

	mu              sync.Mutex
	cond            *sync.Cond
	state           string
	lines           []string
	prompt          *PromptEvent
	promptDelivered bool
	errMsg          string
	sshSes          *SSHClientSession
	detailActive    bool
	detailCh        chan bool
}

// TerminalOpenRequest configures an interactive PTY shell across any of the 4 channels.
type TerminalOpenRequest struct {
	Transport       string                     `json:"transport,omitempty"`
	SSH             SSHConnectConfig           `json:"ssh,omitempty"`
	Connection      *sshcore.ConnectionRequest `json:"connection,omitempty"`
	PeerNodeID      string                     `json:"peerNodeId,omitempty"`
	IsPeerSelfHost  bool                       `json:"isPeerSelfHost,omitempty"`
	PromptSessionID string                     `json:"promptSessionId,omitempty"`
	SessionID       string                     `json:"sessionId,omitempty"`
	PTYSessionID    string                     `json:"ptySessionId,omitempty"`
	ReceivedBytes   uint64                     `json:"receivedBytes,omitempty"`
	ResumeOffset    uint64                     `json:"resumeOffset,omitempty"`
	Cols            int                        `json:"cols"`
	Rows            int                        `json:"rows"`
	Term            string                     `json:"term,omitempty"`
}

type TerminalMetaEvent struct {
	State         string         `json:"state"` // "connected", "link_changed", "control_denied", "prompt", "exited", "error"
	LinkType      proto.LinkType `json:"linkType,omitempty"`
	PTYSessionID  string         `json:"ptySessionId,omitempty"`
	Resumed       bool           `json:"resumed,omitempty"`
	ReceivedBytes uint64         `json:"receivedBytes,omitempty"`
	Prompt        *PromptEvent   `json:"prompt,omitempty"`
	ExitCode      int            `json:"exitCode,omitempty"`
	Error         string         `json:"error,omitempty"`
}

type terminalHandle struct {
	ctx    context.Context
	cancel context.CancelFunc

	mu          sync.Mutex
	cond        *sync.Cond
	metaQueue   []TerminalMetaEvent
	termSess    *TerminalSession
	sshSes      *SSHClientSession
	pendingCols int
	pendingRows int
	closed      bool
}

type BridgeManager struct {
	mu                sync.Mutex
	stateDir          string
	engine            *MeshMobileEngine
	pool              *sshcore.Pool
	forwards          *sshcore.ForwardManager
	broker            *conn.Broker
	pollAdapter       *netd.LegacyPromptPoller // removed alongside cbridge pollSSHPrompts in P1-05
	lifecycle         *conn.SessionLifecycle
	memTrust          *conn.FileTrustStore
	customTrustStores map[string]*conn.FileTrustStore
	knownHostsPaths   map[string]struct{}
	nextID            atomic.Int64
	collectors        sync.Map // int64 -> *collectorSession
	terminals         sync.Map // int64 -> *terminalHandle
}

var GlobalBridge = &BridgeManager{}

func (m *BridgeManager) sshPool() *sshcore.Pool {
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.pool == nil {
		m.pool = sshcore.NewPool()
	}
	return m.pool
}

func (m *BridgeManager) sshForwards() *sshcore.ForwardManager {
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.pool == nil {
		m.pool = sshcore.NewPool()
	}
	if m.forwards == nil {
		lifecycle := m.ensureLifecycleLocked()
		m.forwards = sshcore.NewForwardManager(
			m.pool,
			sshcore.WithForwardReconnectPolicy(lifecycle.ForwardReconnectPolicy()),
		)
	}
	return m.forwards
}

func (m *BridgeManager) ensureBrokerLocked() *conn.Broker {
	if m.broker == nil {
		m.broker = conn.NewPromptBroker()
	}
	if m.pollAdapter == nil {
		m.pollAdapter = netd.NewLegacyPromptPoller(m.broker)
	}
	return m.broker
}

func (m *BridgeManager) promptBroker() *conn.Broker {
	m.mu.Lock()
	defer m.mu.Unlock()
	return m.ensureBrokerLocked()
}

func (m *BridgeManager) promptPoller() *netd.LegacyPromptPoller {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.ensureBrokerLocked()
	return m.pollAdapter
}

func (m *BridgeManager) newLifecycleLocked() *conn.SessionLifecycle {
	return conn.NewLifecycle(conn.LifecycleConfig{
		OnSleep: func() {
			m.sshPool().SetKeepalivePaused(true)
		},
		OnWake: func() {
			pool := m.sshPool()
			pool.SetKeepalivePaused(false)
			pool.TriggerProbeNow()
		},
		OnNetworkChanged: func() {
			m.sshPool().TriggerProbeNow()
		},
	})
}

func (m *BridgeManager) ensureLifecycleLocked() *conn.SessionLifecycle {
	if m.lifecycle == nil {
		m.lifecycle = m.newLifecycleLocked()
	}
	return m.lifecycle
}

func (m *BridgeManager) sessionLifecycle() *conn.SessionLifecycle {
	m.mu.Lock()
	defer m.mu.Unlock()
	return m.ensureLifecycleLocked()
}

func (m *BridgeManager) planner(eng *MeshMobileEngine) *conn.RoutePlanner {
	return mobilePlanner(eng)
}

func (m *BridgeManager) planSSHRequest(
	ctx context.Context,
	eng *MeshMobileEngine,
	connReq sshcore.ConnectionRequest,
	rawTransport string,
	kind conn.StreamKind,
) (conn.RoutePlan, sshcore.ConnectionRequest, error) {
	connReq = normalizeJumpChain(connReq)
	target, err := targetFromConnectionRequest(connReq, rawTransport)
	if err != nil {
		return conn.RoutePlan{}, sshcore.ConnectionRequest{}, err
	}
	plan, err := m.planner(eng).PlanFor(ctx, target, kind)
	if err != nil {
		return plan, sshcore.ConnectionRequest{}, err
	}
	if len(plan.Candidates) == 0 {
		return plan, sshcore.ConnectionRequest{}, fmt.Errorf("%w: route plan has no candidates", conn.ErrRouteUnavailable)
	}
	step := plan.Candidates[0]
	if step.Kind == proto.RouteLocal || step.Engine == proto.EngineNetd {
		return plan, normalizeJumpChain(plan.Target.ToConnectionRequest(step)), nil
	}
	planned, err := planToConnectionRequest(plan, connReq.PoolLane, connReq.KnownHostsPath)
	if err != nil {
		return plan, sshcore.ConnectionRequest{}, err
	}
	return plan, planned, nil
}

func (m *BridgeManager) trustStoreForPath(eng *MeshMobileEngine, knownHostsPath string) *conn.FileTrustStore {
	expanded := sshcore.ExpandPath(knownHostsPath)
	if expanded != "" {
		clean := filepath.Clean(expanded)
		if eng != nil && eng.TrustStore() != nil && eng.TrustStore().Path() != "" && filepath.Clean(eng.TrustStore().Path()) == clean {
			return eng.TrustStore()
		}
		m.mu.Lock()
		if existing, ok := m.customTrustStores[clean]; ok {
			m.mu.Unlock()
			return existing
		}
		m.mu.Unlock()
		if created, err := conn.NewFileTrustStore(clean, conn.WithUserKnownHostsPath("")); err == nil {
			m.mu.Lock()
			if m.customTrustStores == nil {
				m.customTrustStores = make(map[string]*conn.FileTrustStore)
			}
			if existing, ok := m.customTrustStores[clean]; ok {
				m.mu.Unlock()
				return existing
			}
			m.customTrustStores[clean] = created
			m.mu.Unlock()
			return created
		}
	}
	if eng != nil && eng.TrustStore() != nil {
		return eng.TrustStore()
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.memTrust == nil {
		m.memTrust, _ = conn.NewFileTrustStore("", conn.WithUserKnownHostsPath(""))
	}
	return m.memTrust
}

func (m *BridgeManager) lookupOrOpenCustomTrustStore(cleanPath string) (*conn.FileTrustStore, error) {
	m.mu.Lock()
	existing := m.customTrustStores[cleanPath]
	m.mu.Unlock()
	if existing != nil {
		return existing, nil
	}
	return conn.NewFileTrustStore(cleanPath, conn.WithUserKnownHostsPath(""))
}

func (m *BridgeManager) recordKnownHostsPath(p string) {
	expanded := sshcore.ExpandPath(p)
	if expanded == "" {
		return
	}
	m.mu.Lock()
	if m.knownHostsPaths == nil {
		m.knownHostsPaths = make(map[string]struct{})
	}
	m.knownHostsPaths[expanded] = struct{}{}
	m.mu.Unlock()
}

func (m *BridgeManager) candidateKnownHostsPaths(extra string) []string {
	seen := make(map[string]struct{})
	var out []string
	add := func(p string) {
		p = sshcore.ExpandPath(p)
		if p == "" {
			return
		}
		if _, ok := seen[p]; !ok {
			seen[p] = struct{}{}
			out = append(out, p)
		}
	}
	add(extra)
	m.mu.Lock()
	stateDir := m.stateDir
	for p := range m.knownHostsPaths {
		add(p)
	}
	m.mu.Unlock()
	if stateDir != "" {
		add(filepath.Join(stateDir, "known_hosts"))
		if parent := filepath.Dir(stateDir); parent != "" && parent != stateDir {
			add(filepath.Join(parent, "known_hosts"))
		}
	}
	return out
}

func (m *BridgeManager) Init(stateDir string) error {
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.pool == nil {
		m.pool = sshcore.NewPool()
	}
	lifecycle := m.ensureLifecycleLocked()
	if m.forwards == nil {
		m.forwards = sshcore.NewForwardManager(
			m.pool,
			sshcore.WithForwardReconnectPolicy(lifecycle.ForwardReconnectPolicy()),
		)
	}
	m.ensureBrokerLocked()
	if m.engine != nil && m.stateDir == stateDir {
		return nil
	}
	eng, err := NewMeshMobileEngine(stateDir)
	if err != nil {
		return err
	}
	if m.engine != nil {
		_ = m.engine.Close()
		if m.pollAdapter != nil {
			m.pollAdapter.Close()
			m.pollAdapter = nil
		}
		m.ensureBrokerLocked()
	}
	m.stateDir = stateDir
	m.engine = eng
	return nil
}

func (m *BridgeManager) getEngine() (*MeshMobileEngine, error) {
	m.mu.Lock()
	eng := m.engine
	m.mu.Unlock()
	if eng == nil {
		return nil, errors.New("移动桥接引擎尚未初始化")
	}
	return eng, nil
}

func (m *BridgeManager) getEngineOrNil() *MeshMobileEngine {
	m.mu.Lock()
	eng := m.engine
	m.mu.Unlock()
	return eng
}

func firstNonEmpty(vals ...string) string {
	for _, v := range vals {
		if t := strings.TrimSpace(v); t != "" {
			return t
		}
	}
	return ""
}

type meshCallEnvelope struct {
	Action          string                     `json:"action"`
	ServerURL       string                     `json:"serverUrl,omitempty"`
	Username        string                     `json:"username,omitempty"`
	Password        string                     `json:"password,omitempty"`
	TOTPCode        string                     `json:"totpCode,omitempty"`
	DeviceName      string                     `json:"deviceName,omitempty"`
	MachineID       string                     `json:"machineId,omitempty"`
	Bundle          *AuthSessionBundle         `json:"bundle,omitempty"`
	PeerID          string                     `json:"peerId,omitempty"`
	NodeID          string                     `json:"nodeId,omitempty"`
	Code            string                     `json:"code,omitempty"`
	ScopeKey        string                     `json:"scopeKey,omitempty"`
	Target          string                     `json:"target,omitempty"`
	KeyType         string                     `json:"keyType,omitempty"`
	Fingerprint     string                     `json:"fingerprint,omitempty"`
	ServerID        string                     `json:"serverId,omitempty"`
	Host            string                     `json:"host,omitempty"`
	Port            int                        `json:"port,omitempty"`
	KnownHostsPath  string                     `json:"knownHostsPath,omitempty"`
	Connection      *sshcore.ConnectionRequest `json:"connection,omitempty"`
	Rules           []sshcore.PortForwardRule  `json:"rules,omitempty"`
	Comment         string                     `json:"comment,omitempty"`
	SavePath        string                     `json:"savePath,omitempty"`
	Overwrite       bool                       `json:"overwrite,omitempty"`
	PublicKey       string                     `json:"publicKey,omitempty"`
	PublicKeyLine   string                     `json:"publicKeyLine,omitempty"`
	SessionID       string                     `json:"sessionId,omitempty"`
	PromptSessionID string                     `json:"promptSessionId,omitempty"`
	TimeoutSeconds  int                        `json:"timeoutSeconds,omitempty"`
	TimeoutMs       int                        `json:"timeoutMs,omitempty"`
	PreferCached    bool                       `json:"preferCached,omitempty"`
	MaxAgeMs        int64                      `json:"maxAgeMs,omitempty"`
	PromptID        string                     `json:"promptId,omitempty"`
	Accepted        bool                       `json:"accepted,omitempty"`
	Secret          string                     `json:"secret,omitempty"`
	Remember        bool                       `json:"remember,omitempty"`
	Answers         []string                   `json:"answers,omitempty"`
	Reason          string                     `json:"reason,omitempty"`
	Method          string                     `json:"method,omitempty"`
	Path            string                     `json:"path,omitempty"`
	Body            json.RawMessage            `json:"body,omitempty"`
	Handle          int64                      `json:"handle,omitempty"`
	ID              string                     `json:"id,omitempty"`
	ForwardID       string                     `json:"forwardId,omitempty"`
	RemotePort      int                        `json:"remotePort,omitempty"`
	LocalPort       int                        `json:"localPort,omitempty"`
}

func jsonErrorString(err error) string {
	msg := "unknown error"
	if err != nil && err.Error() != "" {
		msg = err.Error()
	}
	raw, _ := json.Marshal(map[string]any{
		"ok":    false,
		"error": msg,
	})
	return string(raw)
}

func jsonOKString(payload map[string]any) string {
	if payload == nil {
		payload = map[string]any{}
	}
	payload["ok"] = true
	raw, _ := json.Marshal(payload)
	return string(raw)
}

func (m *BridgeManager) sshDialOptions(
	eng *MeshMobileEngine,
	connReq sshcore.ConnectionRequest,
	promptSessionID string,
) sshcore.DialOptions {
	connReq = normalizeJumpChain(connReq)
	timeout := normalizeTimeout(connReq.TimeoutSeconds)
	sid := strings.TrimSpace(promptSessionID)

	var (
		promptBroker conn.PromptBroker
		promptAsker  sshcore.PromptAsker
		interactive  bool
	)
	if sid != "" {
		b := m.promptBroker()
		promptBroker = b
		promptAsker = b
		interactive = true
	}

	m.recordKnownHostsPath(connReq.KnownHostsPath)
	store := m.trustStoreForPath(eng, connReq.KnownHostsPath)

	dialCfg := conn.NetDialerConfig{Timeout: timeout}
	if eng != nil {
		dialCfg.MeshSubnet = eng.DialSubnetTCP
		dialCfg.MeshHostSSH = eng.DialHostSSH
	}

	return sshcore.DialOptions{
		Transport:       mobileNetDialer(dialCfg).Transport(),
		HostKeyCallback: store.HostKeyCallbackForRequest(connReq, promptBroker, sid, interactive),
		Broker:          promptAsker,
		PromptSessionID: sid,
	}
}

func splitHostPortDefault(raw string, defPort int) (string, int) {
	s := strings.TrimSpace(raw)
	if s == "" {
		return "", normalizePort(defPort)
	}
	if h, ps, err := net.SplitHostPort(s); err == nil {
		if p, perr := strconv.Atoi(ps); perr == nil && p > 0 && p <= 65535 {
			return strings.TrimSpace(h), p
		}
	}
	clean := s
	if strings.HasPrefix(clean, "[") && strings.HasSuffix(clean, "]") && !strings.Contains(clean, "]:") {
		clean = clean[1 : len(clean)-1]
	}
	return strings.TrimSpace(clean), normalizePort(defPort)
}

func splitLegacyJumpTarget(rest string) (via, hostPort string, ok bool) {
	lastColon := strings.LastIndexByte(rest, ':')
	if lastColon <= 0 || lastColon+1 >= len(rest) {
		return "", "", false
	}
	if p, err := strconv.Atoi(rest[lastColon+1:]); err != nil || p <= 0 || p > 65535 {
		return "", "", false
	}
	before := rest[:lastColon]
	if strings.HasSuffix(before, "]") {
		if open := strings.LastIndexByte(before, '['); open > 1 && before[open-1] == ':' {
			return strings.TrimSpace(before[:open-1]), rest[open:], true
		}
		return "", "", false
	}
	if prev := strings.LastIndexByte(before, ':'); prev > 0 {
		return strings.TrimSpace(before[:prev]), rest[prev+1:], true
	}
	return "", "", false
}

func parseLegacyHostKeyTarget(scopeKey, fallbackHost string, fallbackPort int) (string, int) {
	defPort := normalizePort(fallbackPort)
	raw := strings.TrimSpace(scopeKey)
	if raw == "" {
		return splitHostPortDefault(fallbackHost, defPort)
	}
	low := strings.ToLower(raw)
	switch {
	case strings.HasPrefix(low, "airtty-scope-"):
		return raw, defPort
	case strings.HasPrefix(low, "direct:"):
		return splitHostPortDefault(raw[len("direct:"):], defPort)
	case strings.HasPrefix(low, "ssh:"):
		return splitHostPortDefault(raw[len("ssh:"):], defPort)
	case strings.HasPrefix(low, "mesh-host-ssh:"):
		rest := strings.TrimSpace(raw[len("mesh-host-ssh:"):])
		if rest == "" {
			return "", 22
		}
		if peerID, hp, hasColon := strings.Cut(rest, ":"); hasColon && strings.TrimSpace(peerID) != "" {
			h, p := splitHostPortDefault(hp, 22)
			if h != "" {
				th, tp, _ := conn.TrustName(conn.Target{
					Host:        h,
					Port:        p,
					PeerNodeID:  strings.TrimSpace(peerID),
					PeerService: proto.PeerServiceHostSSH,
					JumpChain:   []sshcore.JumpConfig{{Host: ""}},
				})
				return th, tp
			}
		}
		return sshcore.HostSSHKnownHostAlias(rest), 22
	case strings.HasPrefix(low, "peer:"):
		rest := strings.TrimSpace(raw[len("peer:"):])
		if peerID, hp, hasColon := strings.Cut(rest, ":"); hasColon && strings.TrimSpace(peerID) != "" {
			h, p := splitHostPortDefault(hp, 22)
			if h != "" {
				th, tp, _ := conn.TrustName(conn.Target{
					Host:        h,
					Port:        p,
					PeerNodeID:  strings.TrimSpace(peerID),
					PeerService: proto.PeerServiceSubnet,
				})
				return th, tp
			}
		}
		return splitHostPortDefault(rest, defPort)
	case strings.HasPrefix(low, "jump:"):
		rest := strings.TrimSpace(raw[len("jump:"):])
		if via, hp, ok := splitLegacyJumpTarget(rest); ok {
			h, p := splitHostPortDefault(hp, 22)
			if h != "" {
				var chain []sshcore.JumpConfig
				for _, seg := range strings.Split(via, "->") {
					jh, jp := splitHostPortDefault(seg, 22)
					if jh != "" {
						chain = append(chain, sshcore.JumpConfig{Host: jh, Port: jp})
					}
				}
				if len(chain) > 0 {
					th, tp, _ := conn.TrustName(conn.Target{
						Host:      h,
						Port:      p,
						JumpChain: chain,
					})
					return th, tp
				}
				return h, p
			}
		}
		return splitHostPortDefault(rest, defPort)
	default:
		return splitHostPortDefault(raw, defPort)
	}
}

func (m *BridgeManager) MeshCall(reqJSON string) string {
	var req meshCallEnvelope
	if err := json.Unmarshal([]byte(reqJSON), &req); err != nil {
		return jsonErrorString(fmt.Errorf("解析请求失败: %w", err))
	}

	engOrNil := m.getEngineOrNil()

	// Actions that do not require an active Mesh login (and work purely on sshcore + local trust store).
	switch req.Action {
	case "generateSSHKey":
		pair, err := sshcore.GenerateEd25519KeyPair(req.Comment, req.SavePath, req.Overwrite)
		if err != nil {
			return jsonErrorString(err)
		}
		raw, _ := json.Marshal(struct {
			OK bool `json:"ok"`
			sshcore.GeneratedKeyPair
		}{
			OK:               true,
			GeneratedKeyPair: pair,
		})
		return string(raw)

	case "pollSSHPrompts":
		sid := firstNonEmpty(req.SessionID, req.PromptSessionID)
		timeoutMs := req.TimeoutMs
		if timeoutMs <= 0 {
			timeoutMs = 5000
		}
		if timeoutMs > 30000 {
			timeoutMs = 30000
		}
		items := m.promptPoller().Poll(context.Background(), sid, time.Duration(timeoutMs)*time.Millisecond)
		if items == nil {
			items = []conn.Prompt{}
		}
		return jsonOKString(map[string]any{"prompts": items})

	case "respondSSHPrompt":
		pid := strings.TrimSpace(req.PromptID)
		if pid == "" {
			return jsonErrorString(errors.New("promptId is required"))
		}
		ans := conn.PromptAnswer{
			PromptID: pid,
			Accepted: req.Accepted,
			Secret:   req.Secret,
			Remember: req.Remember,
			Answers:  req.Answers,
			Reason:   strings.TrimSpace(req.Reason),
		}
		if err := m.promptBroker().Respond(pid, ans); err != nil {
			raw, _ := json.Marshal(map[string]any{"ok": false, "error": err.Error()})
			return string(raw)
		}
		raw, _ := json.Marshal(map[string]any{"ok": true})
		return string(raw)

	case "testSSH":
		var connReq sshcore.ConnectionRequest
		if req.Connection != nil {
			connReq = *req.Connection
		} else if err := json.Unmarshal([]byte(reqJSON), &connReq); err != nil {
			return jsonErrorString(fmt.Errorf("解析测试连接参数失败: %w", err))
		}
		connReq = normalizeJumpChain(connReq)
		if req.TimeoutSeconds > 0 && connReq.TimeoutSeconds <= 0 {
			connReq.TimeoutSeconds = req.TimeoutSeconds
		}
		sid := firstNonEmpty(req.PromptSessionID, req.SessionID)
		opTimeout := normalizeTimeout(connReq.TimeoutSeconds) + 10*time.Second
		if sid != "" && opTimeout < 3*time.Minute {
			opTimeout = 3 * time.Minute
		}
		opCtx, cancelOp := context.WithTimeout(context.Background(), opTimeout)
		defer cancelOp()
		if sid != "" {
			defer m.promptBroker().CancelSession(sid)
		}
		plan, plannedReq, perr := m.planSSHRequest(opCtx, engOrNil, connReq, "", conn.StreamKindPTY)
		if perr != nil {
			raw, _ := json.Marshal(sshcore.ProbeReport{
				OK:          false,
				FailedStage: string(conn.StageRoute),
				Error:       perr.Error(),
			})
			return string(raw)
		}
		if len(plan.Candidates) == 0 || plan.Candidates[0].Engine != proto.EngineSSHCore {
			raw, _ := json.Marshal(sshcore.ProbeReport{
				OK:          false,
				FailedStage: string(conn.StageRoute),
				Error:       conn.ErrNotDialable.Error(),
			})
			return string(raw)
		}
		report := sshcore.TestConnection(opCtx, plannedReq, m.sshDialOptions(engOrNil, plannedReq, sid))
		raw, _ := json.Marshal(report)
		return string(raw)

	case "deploySSHKey":
		var connReq sshcore.ConnectionRequest
		if req.Connection != nil {
			connReq = *req.Connection
		} else if err := json.Unmarshal([]byte(reqJSON), &connReq); err != nil {
			return jsonErrorString(fmt.Errorf("解析部署公钥参数失败: %w", err))
		}
		connReq = normalizeJumpChain(connReq)
		pubLine := firstNonEmpty(req.PublicKey, req.PublicKeyLine)
		sid := firstNonEmpty(req.PromptSessionID, req.SessionID)
		opTimeout := normalizeTimeout(connReq.TimeoutSeconds) + 15*time.Second
		if sid != "" && opTimeout < 3*time.Minute {
			opTimeout = 3 * time.Minute
		}
		opCtx, cancelOp := context.WithTimeout(context.Background(), opTimeout)
		defer cancelOp()
		if sid != "" {
			defer m.promptBroker().CancelSession(sid)
		}
		plan, plannedReq, perr := m.planSSHRequest(opCtx, engOrNil, connReq, "", conn.StreamKindExec)
		if perr != nil {
			raw, _ := json.Marshal(sshcore.DeployKeyResult{OK: false, Message: perr.Error()})
			return string(raw)
		}
		if len(plan.Candidates) == 0 || plan.Candidates[0].Engine != proto.EngineSSHCore {
			raw, _ := json.Marshal(sshcore.DeployKeyResult{OK: false, Message: conn.ErrNotDialable.Error()})
			return string(raw)
		}
		res, _ := sshcore.DeployPublicKeyWithPool(opCtx, m.sshPool(), plannedReq, pubLine, m.sshDialOptions(engOrNil, plannedReq, sid))
		raw, _ := json.Marshal(res)
		return string(raw)

	case "measureSSHRTT":
		sid := strings.TrimSpace(req.ServerID)
		if sid == "" {
			raw, _ := json.Marshal(map[string]any{
				"ok":       false,
				"serverId": "",
				"rttMs":    int64(0),
				"error":    "serverId is required",
			})
			return string(raw)
		}
		timeout := 5 * time.Second
		if req.TimeoutMs > 0 {
			timeout = time.Duration(req.TimeoutMs) * time.Millisecond
			if timeout > 30*time.Second {
				timeout = 30 * time.Second
			}
		}
		rttCtx, cancelRTT := context.WithTimeout(context.Background(), timeout+time.Second)
		defer cancelRTT()
		rttMs, err := m.sshPool().MeasureRTT(rttCtx, sid, timeout)
		if err != nil {
			raw, _ := json.Marshal(map[string]any{
				"ok":       false,
				"serverId": sid,
				"rttMs":    int64(0),
				"error":    err.Error(),
			})
			return string(raw)
		}
		raw, _ := json.Marshal(map[string]any{
			"ok":       true,
			"serverId": sid,
			"rttMs":    rttMs,
			"error":    "",
		})
		return string(raw)

	case "syncPortForwards":
		sid := strings.TrimSpace(req.ServerID)
		if sid == "" && req.Connection != nil {
			sid = strings.TrimSpace(req.Connection.ServerID)
		}
		if sid == "" {
			return jsonErrorString(errors.New("serverId is required"))
		}
		promptSID := firstNonEmpty(req.PromptSessionID, req.SessionID)
		opTimeout := 30 * time.Second
		if req.Connection != nil {
			opTimeout = normalizeTimeout(req.Connection.TimeoutSeconds) + 15*time.Second
		}
		if promptSID != "" && opTimeout < 3*time.Minute {
			opTimeout = 3 * time.Minute
		}
		opCtx, cancelOp := context.WithTimeout(context.Background(), opTimeout)
		defer cancelOp()
		if promptSID != "" {
			defer m.promptBroker().CancelSession(promptSID)
		}
		var dialOpts sshcore.DialOptions
		var plannedConn *sshcore.ConnectionRequest
		if req.Connection != nil {
			normConn := normalizeJumpChain(*req.Connection)
			plan, plannedReq, perr := m.planSSHRequest(opCtx, engOrNil, normConn, "", conn.StreamKindPTY)
			if perr != nil {
				raw, _ := json.Marshal(map[string]any{
					"ok":       false,
					"serverId": sid,
					"statuses": []sshcore.PortForwardStatus{},
					"error":    perr.Error(),
				})
				return string(raw)
			}
			if len(plan.Candidates) == 0 || plan.Candidates[0].Engine != proto.EngineSSHCore {
				raw, _ := json.Marshal(map[string]any{
					"ok":       false,
					"serverId": sid,
					"statuses": []sshcore.PortForwardStatus{},
					"error":    conn.ErrNotDialable.Error(),
				})
				return string(raw)
			}
			plannedConn = &plannedReq
			dialOpts = m.sshDialOptions(engOrNil, plannedReq, promptSID)
		}
		statuses, err := m.sshForwards().SyncForwards(opCtx, sid, plannedConn, req.Rules, dialOpts)
		if statuses == nil {
			statuses = []sshcore.PortForwardStatus{}
		}
		resp := map[string]any{
			"ok":       err == nil,
			"serverId": sid,
			"statuses": statuses,
			"error":    "",
		}
		if err != nil {
			resp["error"] = err.Error()
		}
		raw, _ := json.Marshal(resp)
		return string(raw)

	case "listPortForwards":
		sid := strings.TrimSpace(req.ServerID)
		statuses := m.sshForwards().ListForwards(sid)
		if statuses == nil {
			statuses = []sshcore.PortForwardStatus{}
		}
		return jsonOKString(map[string]any{
			"serverId": sid,
			"statuses": statuses,
		})

	case "disconnectSSH":
		sid := strings.TrimSpace(req.ServerID)
		if sid == "" {
			return jsonErrorString(errors.New("serverId is required"))
		}
		m.sshForwards().CloseServer(sid)
		closed := m.sshPool().Disconnect(sid)
		return jsonOKString(map[string]any{
			"closed": closed,
		})

	case "resetKnownHost":
		host := strings.TrimSpace(req.Host)
		if host == "" {
			return jsonErrorString(errors.New("host is required"))
		}
		port := normalizePort(req.Port)
		totalRemoved := 0
		var softErr error
		seenPaths := make(map[string]struct{})
		recordSoftOrFail := func(err error) string {
			if errors.Is(err, conn.ErrTrustReadOnly) || errors.Is(err, conn.ErrTrustHashed) {
				if softErr == nil {
					softErr = err
				}
				return ""
			}
			return jsonErrorString(err)
		}
		if engOrNil != nil && engOrNil.TrustStore() != nil {
			if p := engOrNil.TrustStore().Path(); p != "" {
				seenPaths[filepath.Clean(p)] = struct{}{}
			}
			removed, err := engOrNil.TrustStore().ResetWithCount(host, port)
			if err != nil {
				if resp := recordSoftOrFail(err); resp != "" {
					return resp
				}
			}
			totalRemoved += removed
		} else {
			m.mu.Lock()
			mem := m.memTrust
			m.mu.Unlock()
			if mem != nil {
				removed, err := mem.ResetWithCount(host, port)
				if err != nil {
					if resp := recordSoftOrFail(err); resp != "" {
						return resp
					}
				}
				totalRemoved += removed
			}
		}
		for _, khPath := range m.candidateKnownHostsPaths(req.KnownHostsPath) {
			clean := filepath.Clean(khPath)
			if _, dup := seenPaths[clean]; dup {
				continue
			}
			seenPaths[clean] = struct{}{}
			st, serr := m.lookupOrOpenCustomTrustStore(clean)
			if serr != nil {
				return jsonErrorString(serr)
			}
			removed, err := st.ResetWithCount(host, port)
			if err != nil {
				if resp := recordSoftOrFail(err); resp != "" {
					return resp
				}
			}
			totalRemoved += removed
		}
		if totalRemoved == 0 && softErr != nil {
			return jsonErrorString(softErr)
		}
		return jsonOKString(map[string]any{
			"removed": totalRemoved,
		})

	case "listKnownHosts":
		entries := []conn.TrustEntry{}
		if engOrNil != nil && engOrNil.TrustStore() != nil {
			listed, err := engOrNil.TrustStore().List()
			if err != nil {
				return jsonErrorString(err)
			}
			if listed != nil {
				entries = listed
			}
		}
		return jsonOKString(map[string]any{
			"entries": entries,
		})

	case "detachTerminal":
		sid, rx, err := m.DetachTerminal(req.Handle)
		if err != nil {
			return jsonErrorString(err)
		}
		return jsonOKString(map[string]any{
			"ptySessionId":  sid,
			"receivedBytes": rx,
		})

	case "probeSSHCWD":
		sid := strings.TrimSpace(req.ServerID)
		if sid == "" {
			return jsonErrorString(errors.New("serverId is required"))
		}
		timeout := 4 * time.Second
		if req.TimeoutMs > 0 {
			timeout = time.Duration(req.TimeoutMs) * time.Millisecond
			if timeout > 15*time.Second {
				timeout = 15 * time.Second
			}
		}
		probeCtx, cancelProbe := context.WithTimeout(context.Background(), timeout)
		defer cancelProbe()
		cwd, err := m.ProbeSSHCWD(probeCtx, sid)
		if err != nil {
			return jsonErrorString(err)
		}
		return jsonOKString(map[string]any{
			"serverId": sid,
			"cwd":      cwd,
		})

	case "discoverSSHAgents":
		agents := sshcore.DiscoverAgentSockets()
		if agents == nil {
			agents = []sshcore.AgentSocketCandidate{}
		}
		return jsonOKString(map[string]any{
			"agents": agents,
		})
	}

	eng, err := m.getEngine()
	if err != nil {
		return jsonErrorString(err)
	}

	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()

	switch req.Action {
	case "setDeviceMachineId":
		hash, detNodeID, err := eng.SetDeviceMachineID(req.MachineID)
		if err != nil {
			return jsonErrorString(err)
		}
		return jsonOKString(map[string]any{
			"machineIdHash":       hash,
			"deterministicNodeId": detNodeID,
		})

	case "meshControl":
		timeout := 20 * time.Second
		if req.TimeoutSeconds > 0 {
			timeout = normalizeTimeout(req.TimeoutSeconds)
		}
		cctx, ccancel := context.WithTimeout(context.Background(), timeout)
		defer ccancel()
		reqBodyBytes := bytes.TrimSpace(req.Body)
		if len(reqBodyBytes) > 0 && reqBodyBytes[0] == '"' {
			var unwrapped string
			if uerr := json.Unmarshal(reqBodyBytes, &unwrapped); uerr == nil {
				reqBodyBytes = []byte(unwrapped)
			}
		} else if bytes.Equal(reqBodyBytes, []byte("null")) {
			reqBodyBytes = nil
		}
		code, respBody, err := eng.DispatchControlHTTP(cctx, req.Method, req.Path, reqBodyBytes)
		if err != nil {
			return jsonErrorString(err)
		}
		ok := code >= 200 && code < 300
		errMsg := ""
		totpRequired := false
		if !ok {
			var errEnv struct {
				Error        string `json:"error"`
				TOTPRequired bool   `json:"totpRequired"`
			}
			if json.Unmarshal(respBody, &errEnv) == nil {
				totpRequired = errEnv.TOTPRequired
				if errEnv.Error != "" {
					errMsg = errEnv.Error
				} else {
					errMsg = strings.TrimSpace(string(respBody))
				}
			} else {
				errMsg = strings.TrimSpace(string(respBody))
			}
		}
		var bodyVal any
		if len(bytes.TrimSpace(respBody)) > 0 && json.Valid(respBody) {
			bodyVal = json.RawMessage(respBody)
		} else {
			bodyVal = string(respBody)
		}
		outEnv := map[string]any{
			"ok":         ok,
			"statusCode": code,
			"body":       bodyVal,
			"error":      errMsg,
		}
		if totpRequired {
			outEnv["totpRequired"] = true
		}
		raw, _ := json.Marshal(outEnv)
		return string(raw)

	case "login":
		b, err := eng.LoginWithTOTP(ctx, req.ServerURL, req.Username, req.Password, req.TOTPCode, req.DeviceName)
		if err != nil {
			var apiErr *ServerAPIError
			if errors.As(err, &apiErr) && apiErr != nil && apiErr.TOTPRequired {
				msg := apiErr.Message
				if msg == "" {
					msg = err.Error()
				}
				raw, _ := json.Marshal(map[string]any{
					"ok":           false,
					"error":        msg,
					"totpRequired": true,
				})
				return string(raw)
			}
			return jsonErrorString(err)
		}
		return jsonOKString(map[string]any{"bundle": b})

	case "register":
		b, err := eng.RegisterWithTOTP(ctx, req.ServerURL, req.Username, req.Password, req.TOTPCode, req.DeviceName)
		if err != nil {
			return jsonErrorString(err)
		}
		return jsonOKString(map[string]any{"bundle": b})

	case "restoreSession":
		if req.Bundle == nil {
			return jsonErrorString(errors.New("missing session bundle"))
		}
		b, err := eng.RestoreSession(ctx, *req.Bundle)
		if err != nil {
			return jsonErrorString(err)
		}
		return jsonOKString(map[string]any{"bundle": b})

	case "refreshToken":
		b, err := eng.RefreshToken(ctx)
		if err != nil {
			return jsonErrorString(err)
		}
		return jsonOKString(map[string]any{"bundle": b})

	case "logout":
		st, err := eng.Logout()
		if err != nil {
			return jsonErrorString(err)
		}
		return jsonOKString(map[string]any{"status": st})

	case "status":
		return jsonOKString(map[string]any{"status": eng.Status()})

	case "refreshPeers":
		st, err := eng.RefreshPeers(ctx)
		if err != nil {
			return jsonErrorString(err)
		}
		return jsonOKString(map[string]any{"status": st})

	case "pingPeer":
		peerID := firstNonEmpty(req.PeerID, req.NodeID)
		maxAge := time.Duration(req.MaxAgeMs) * time.Millisecond
		ps, err := eng.PingPeerWithOptions(ctx, peerID, req.PreferCached, maxAge)
		if err != nil {
			return jsonErrorString(err)
		}
		return jsonOKString(map[string]any{"peerStatus": ps})

	case "redeemShare":
		g, err := eng.RedeemShare(ctx, req.ServerURL, req.Code)
		if err != nil {
			return jsonErrorString(err)
		}
		return jsonOKString(map[string]any{"grant": g})

	case "listHostKeys":
		entries, err := eng.TrustStore().List()
		if err != nil {
			return jsonErrorString(err)
		}
		if entries == nil {
			entries = []conn.TrustEntry{}
		}
		return jsonOKString(map[string]any{"hostKeys": entries})

	case "resetHostKey":
		host, port := parseLegacyHostKeyTarget(req.ScopeKey, firstNonEmpty(req.Host, req.Target), req.Port)
		if err := eng.TrustStore().Reset(host, port); err != nil {
			return jsonErrorString(err)
		}
		return jsonOKString(nil)

	case "trustHostKey":
		pubText := firstNonEmpty(req.PublicKey, req.PublicKeyLine)
		if pubText == "" {
			return jsonErrorString(errors.New("publicKey is required"))
		}
		pub, _, _, _, err := ssh.ParseAuthorizedKey([]byte(pubText))
		if err != nil {
			return jsonErrorString(fmt.Errorf("invalid publicKey: %w", err))
		}
		host, port := parseLegacyHostKeyTarget(req.ScopeKey, firstNonEmpty(req.Host, req.Target), req.Port)
		if host == "" {
			return jsonErrorString(errors.New("host or scopeKey is required"))
		}
		if err := eng.TrustStore().Accept(host, port, pub, true); err != nil {
			return jsonErrorString(err)
		}
		return jsonOKString(nil)

	case "hibernate":
		m.sessionLifecycle().NotifyEnvironment(conn.EnvSleep)
		st := eng.Hibernate()
		return jsonOKString(map[string]any{
			"hibernated": true,
			"status":     st,
		})

	case "wake", "wakeOnDemand":
		st, err := eng.WakeOnDemand(ctx)
		if err != nil {
			return jsonErrorString(err)
		}
		m.sessionLifecycle().NotifyEnvironment(conn.EnvWake)
		return jsonOKString(map[string]any{
			"hibernated": false,
			"status":     st,
		})

	case "networkChanged":
		m.sessionLifecycle().NotifyEnvironment(conn.EnvNetworkChanged)
		st := eng.NotifyNetworkChanged(ctx)
		return jsonOKString(map[string]any{
			"hibernated": st.Hibernated,
			"status":     st,
		})

	case "startMeshForward":
		peerID := firstNonEmpty(req.PeerID, req.NodeID)
		fwd, fwds, err := eng.StartLocalForward(ctx, peerID, req.RemotePort, req.LocalPort)
		if err != nil {
			return jsonErrorString(err)
		}
		return jsonOKString(map[string]any{
			"forward":  fwd,
			"forwards": fwds,
		})

	case "stopMeshForward":
		fid := firstNonEmpty(req.ForwardID, req.ID)
		fwds, err := eng.StopLocalForward(fid, req.LocalPort)
		if err != nil {
			return jsonErrorString(err)
		}
		return jsonOKString(map[string]any{
			"forwards": fwds,
		})

	case "listMeshForwards":
		peerID := firstNonEmpty(req.PeerID, req.NodeID)
		return jsonOKString(map[string]any{
			"forwards": eng.ListLocalForwards(peerID),
		})

	default:
		return jsonErrorString(fmt.Errorf("未知操作 %q", req.Action))
	}
}

func promptEventFromConnPrompt(p conn.Prompt) PromptEvent {
	port := normalizePort(p.Port)
	host := strings.TrimSpace(p.Host)
	target := host
	if target != "" && !strings.HasPrefix(strings.ToLower(target), "airtty-scope-") {
		if _, _, err := net.SplitHostPort(target); err != nil {
			target = net.JoinHostPort(strings.Trim(target, "[]"), strconv.Itoa(port))
		}
	}
	scopeKey := "ssh:" + target
	if id, ok := strings.CutPrefix(strings.ToLower(host), "mesh-host-ssh-"); ok {
		scopeKey = "mesh-host-ssh:" + id
	}
	return PromptEvent{
		ID: p.PromptID,
		Check: promptHostKeyView{
			ScopeKey:            scopeKey,
			Target:              target,
			KeyType:             p.Algorithm,
			Fingerprint:         p.Fingerprint,
			IsJumpHost:          p.JumpHop != nil,
			Changed:             p.Kind == sshcore.PromptHostKeyChanged,
			PreviousKeyType:     p.PreviousAlgorithm,
			PreviousFingerprint: p.PreviousFingerprint,
		},
	}
}

func (m *BridgeManager) watchHostKeyPrompts(
	sessionID string,
	onPrompt func(PromptEvent),
	onClear func(promptID string),
) func() {
	b := m.promptBroker()
	promptCh, unsubPrompt := b.Subscribe()
	closedCh, unsubClosed := b.SubscribeClosed()
	done := make(chan struct{})
	var stopOnce sync.Once
	go func() {
		defer close(done)
		for promptCh != nil || closedCh != nil {
			select {
			case p, ok := <-promptCh:
				if !ok {
					promptCh = nil
					continue
				}
				if p.SessionID != sessionID {
					continue
				}
				if p.Kind != sshcore.PromptHostKeyUnknown && p.Kind != sshcore.PromptHostKeyChanged {
					continue
				}
				if onPrompt != nil {
					onPrompt(promptEventFromConnPrompt(p))
				}
			case ev, ok := <-closedCh:
				if !ok {
					closedCh = nil
					continue
				}
				if ev.SessionID != sessionID {
					continue
				}
				if onClear != nil {
					onClear(ev.PromptID)
				}
			}
		}
	}()
	return func() {
		stopOnce.Do(func() {
			unsubPrompt()
			unsubClosed()
			<-done
		})
	}
}

func (m *BridgeManager) RespondPrompt(promptID string, approved bool) bool {
	pid := strings.TrimSpace(promptID)
	if pid == "" {
		return false
	}
	return m.promptBroker().Respond(pid, conn.PromptAnswer{
		PromptID: pid,
		Accepted: approved,
	}) == nil
}

// ============================================================================
// Collector Streaming (SM2)
// ============================================================================

func (m *BridgeManager) StartCollector(reqJSON string) int64 {
	id := m.nextID.Add(1)
	ctx, cancel := context.WithCancel(context.Background())
	cs := &collectorSession{
		ctx:          ctx,
		cancel:       cancel,
		state:        "connecting",
		detailActive: true,
		detailCh:     make(chan bool, 1),
	}
	cs.cond = sync.NewCond(&cs.mu)
	m.collectors.Store(id, cs)

	var req CollectorStartRequest
	if err := json.Unmarshal([]byte(reqJSON), &req); err != nil {
		cs.mu.Lock()
		cs.state = "error"
		cs.errMsg = fmt.Sprintf("采集参数解析失败: %v", err)
		cs.cond.Broadcast()
		cs.mu.Unlock()
		return id
	}
	if req.DetailInitiallyActive != nil {
		cs.mu.Lock()
		cs.detailActive = *req.DetailInitiallyActive
		cs.mu.Unlock()
	}

	go m.runCollector(cs, req)
	return id
}

// SetCollectorDetail toggles the slow detail channel live for an active in-process collector handle.
// Returns true if the handle exists, false otherwise.
func (m *BridgeManager) SetCollectorDetail(handle int64, detailActive bool) bool {
	val, ok := m.collectors.Load(handle)
	if !ok {
		return false
	}
	cs := val.(*collectorSession)
	cs.mu.Lock()
	cs.detailActive = detailActive
	if cs.detailCh != nil {
		select {
		case <-cs.detailCh:
		default:
		}
		select {
		case cs.detailCh <- detailActive:
		default:
		}
	}
	cs.mu.Unlock()
	return true
}

func (m *BridgeManager) runCollector(cs *collectorSession, req CollectorStartRequest) {
	onLine := func(line string) {
		cs.mu.Lock()
		if len(cs.lines) < 512 {
			cs.lines = append(cs.lines, line)
		} else {
			// Drop oldest frame if UI paused polling
			copy(cs.lines, cs.lines[1:])
			cs.lines[len(cs.lines)-1] = line
		}
		if cs.state == "connecting" || cs.state == "prompt" {
			cs.state = "streaming"
		}
		cs.cond.Broadcast()
		cs.mu.Unlock()
	}

	streamPeerMetrics := func(peerID string) {
		eng, err := m.getEngine()
		if err != nil {
			cs.setError(err)
			return
		}
		err = eng.StreamPeerMetrics(cs.ctx, peerID, onLine)
		if err != nil && cs.ctx.Err() == nil {
			cs.setError(err)
			return
		}
		cs.setStopped()
	}

	transport := strings.ToLower(strings.TrimSpace(req.Transport))
	if transport == "mesh_peer" || req.IsPeerSelfHost {
		var connPeerID string
		if req.Connection != nil {
			connPeerID = req.Connection.PeerNodeID
		}
		streamPeerMetrics(firstNonEmpty(req.PeerNodeID, req.SSH.PeerNodeID, connPeerID))
		return
	}

	basicScript := firstNonEmpty(req.Basic, req.Script)
	eng := m.getEngineOrNil()

	var sshSes *SSHClientSession
	var err error
	if req.Connection != nil {
		connReq := normalizeJumpChain(*req.Connection)
		if strings.TrimSpace(connReq.PoolLane) == "" {
			connReq.PoolLane = sshcore.PoolLaneBulk
		}
		if req.TimeoutSeconds > 0 && connReq.TimeoutSeconds <= 0 {
			connReq.TimeoutSeconds = req.TimeoutSeconds
		}
		if connReq.PeerNodeID == "" && strings.TrimSpace(req.PeerNodeID) != "" {
			connReq.PeerNodeID = strings.TrimSpace(req.PeerNodeID)
		}
		if transport == "mesh_host_ssh" && !sshcore.IsHostSSHRoute(connReq.PeerRoute) {
			connReq.PeerRoute = sshcore.PeerRouteHostSSH
		}
		plan, plannedReq, perr := m.planSSHRequest(cs.ctx, eng, connReq, req.Transport, conn.StreamKindMonitor)
		if perr != nil {
			err = perr
		} else if len(plan.Candidates) > 0 && plan.Candidates[0].Engine == proto.EngineNetd && plan.Candidates[0].PeerService == proto.PeerServicePeer {
			streamPeerMetrics(plan.Target.PeerNodeID)
			return
		} else if len(plan.Candidates) == 0 || plan.Candidates[0].Engine != proto.EngineSSHCore {
			err = conn.ErrNotDialable
		} else {
			promptSID := firstNonEmpty(req.PromptSessionID, req.SessionID, req.SSH.PromptSessionID)
			sshSes, err = func() (*SSHClientSession, error) {
				if promptSID != "" {
					defer m.promptBroker().CancelSession(promptSID)
				}
				pc, aerr := m.sshPool().Acquire(cs.ctx, plannedReq, m.sshDialOptions(eng, plannedReq, promptSID))
				if aerr != nil {
					return nil, aerr
				}
				return &SSHClientSession{
					pooled:   pc,
					client:   pc.Client(),
					closedCh: make(chan struct{}),
				}, nil
			}()
		}
	} else {
		if eng == nil {
			cs.setError(errors.New("移动桥接引擎尚未初始化"))
			return
		}
		sshCfg := req.SSH
		if strings.TrimSpace(sshCfg.PoolLane) == "" {
			sshCfg.PoolLane = sshcore.PoolLaneBulk
		}
		if sshCfg.Transport == "" {
			sshCfg.Transport = req.Transport
		}
		if sshCfg.PeerNodeID == "" && req.PeerNodeID != "" {
			sshCfg.PeerNodeID = req.PeerNodeID
		}
		plan, plannedReq, perr := planSSHConnectConfig(cs.ctx, m.planner(eng), sshCfg, conn.StreamKindMonitor)
		if perr != nil {
			err = perr
		} else if len(plan.Candidates) > 0 && plan.Candidates[0].Engine == proto.EngineNetd && plan.Candidates[0].PeerService == proto.PeerServicePeer {
			streamPeerMetrics(plan.Target.PeerNodeID)
			return
		} else if len(plan.Candidates) == 0 || plan.Candidates[0].Engine != proto.EngineSSHCore {
			err = fmt.Errorf("%w: 不支持的传输模式 %q", ErrInvalidConfig, sshCfg.Transport)
		} else {
			callerSID := firstNonEmpty(sshCfg.PromptSessionID, req.PromptSessionID, req.SessionID)
			promptSID := callerSID
			if promptSID == "" {
				promptSID = "col-" + uuid.NewString()
			}
			sshSes, err = func() (*SSHClientSession, error) {
				stopWatch := m.watchHostKeyPrompts(promptSID, func(ev PromptEvent) {
					evCopy := ev
					cs.mu.Lock()
					cs.prompt = &evCopy
					cs.promptDelivered = false
					cs.state = "prompt"
					cs.cond.Broadcast()
					cs.mu.Unlock()
				}, func(closedID string) {
					cs.mu.Lock()
					if cs.prompt != nil && cs.prompt.ID == closedID {
						cs.prompt = nil
						cs.promptDelivered = false
						if cs.state == "prompt" {
							cs.state = "connecting"
						}
						cs.cond.Broadcast()
					}
					cs.mu.Unlock()
				})
				defer func() {
					m.promptBroker().CancelSession(promptSID)
					stopWatch()
					cs.mu.Lock()
					cs.prompt = nil
					cs.promptDelivered = false
					if cs.state == "prompt" {
						cs.state = "connecting"
					}
					cs.cond.Broadcast()
					cs.mu.Unlock()
				}()
				return connectSSHWithPlan(
					cs.ctx,
					m.sshPool(),
					sshCfg,
					plan,
					plannedReq,
					eng.TrustStore(),
					m.promptBroker(),
					promptSID,
					callerSID != "",
					eng.DialSubnetTCP,
					eng.DialHostSSH,
				)
			}()
		}
	}
	if err != nil {
		if cs.ctx.Err() == nil {
			cs.setError(err)
		} else {
			cs.setStopped()
		}
		return
	}

	cs.mu.Lock()
	cs.sshSes = sshSes
	if cs.state == "connecting" {
		cs.state = "streaming"
	}
	initialDetail := cs.detailActive
	detailCh := cs.detailCh
	cs.cond.Broadcast()
	cs.mu.Unlock()

	defer sshSes.Close()

	err = sshSes.StreamCollectorWithDetail(cs.ctx, basicScript, req.Slow, initialDetail, detailCh, onLine)
	if err != nil && cs.ctx.Err() == nil {
		cs.setError(err)
		return
	}
	cs.setStopped()
}

// ============================================================================
// One-Shot Script Execution (Bounded, Pooled *ssh.Client)
// ============================================================================

const maxInProcessExecOutputBytes = 4 * 1024 * 1024

type execScriptRequest struct {
	Transport       string                     `json:"transport,omitempty"`
	PeerNodeID      string                     `json:"peerNodeId,omitempty"`
	Connection      *sshcore.ConnectionRequest `json:"connection,omitempty"`
	SSH             *SSHConnectConfig          `json:"ssh,omitempty"`
	Script          string                     `json:"script"`
	PromptSessionID string                     `json:"promptSessionId,omitempty"`
	SessionID       string                     `json:"sessionId,omitempty"`
	TimeoutSeconds  int                        `json:"timeoutSeconds,omitempty"`
}

type ExecScriptResponse struct {
	OK       bool   `json:"ok"`
	Stdout   string `json:"stdout"`
	Stderr   string `json:"stderr"`
	ExitCode int    `json:"exitCode"`
	Error    string `json:"error"`
}

func marshalExecScriptResp(resp ExecScriptResponse) string {
	raw, _ := json.Marshal(resp)
	return string(raw)
}

// shouldInvalidateOnSessionError returns true only when a NewSession error reflects a dead,
// EOF, or closed underlying SSH transport. Server channel-open rejections (*ssh.OpenChannelError,
// such as MaxSessions / ResourceShortage / Prohibited) prove the mux is alive and must never
// evict the shared *ssh.Client and drop sibling live sessions.
func shouldInvalidateOnSessionError(pc *sshcore.PooledClient, err error) bool {
	if err == nil || pc == nil {
		return false
	}
	var openErr *ssh.OpenChannelError
	if errors.As(err, &openErr) {
		return false
	}
	if !pc.IsAlive() {
		return true
	}
	if errors.Is(err, io.EOF) ||
		errors.Is(err, io.ErrUnexpectedEOF) ||
		errors.Is(err, io.ErrClosedPipe) ||
		errors.Is(err, net.ErrClosed) {
		return true
	}
	var opErr *net.OpError
	if errors.As(err, &opErr) {
		return true
	}
	msg := strings.ToLower(err.Error())
	for _, tok := range []string{
		"eof",
		"closed network connection",
		"broken pipe",
		"connection reset",
		"connection aborted",
		"ssh: disconnect",
		"mux closed",
		"client closed",
		"unexpected packet in response to channel open",
	} {
		if strings.Contains(msg, tok) {
			return true
		}
	}
	return false
}

// ExecScript executes a bounded one-shot script over `LC_ALL=C sh -s` reusing the pooled *ssh.Client.
func (m *BridgeManager) ExecScript(reqJSON string) string {
	var req execScriptRequest
	if err := json.Unmarshal([]byte(reqJSON), &req); err != nil {
		return marshalExecScriptResp(ExecScriptResponse{
			OK:       false,
			ExitCode: 255,
			Error:    fmt.Sprintf("解析执行参数失败: %v", err),
		})
	}
	if strings.TrimSpace(req.Script) == "" {
		return marshalExecScriptResp(ExecScriptResponse{
			OK:       false,
			ExitCode: 1,
			Error:    "script is empty",
		})
	}

	if req.Connection == nil && req.SSH == nil {
		return marshalExecScriptResp(ExecScriptResponse{
			OK:       false,
			ExitCode: 255,
			Error:    "connection configuration is required",
		})
	}

	var sshPromptSID string
	if req.Connection == nil && req.SSH != nil {
		sshPromptSID = req.SSH.PromptSessionID
	}

	timeoutSec := req.TimeoutSeconds
	if timeoutSec <= 0 {
		timeoutSec = 120
	} else if timeoutSec < 3 {
		timeoutSec = 3
	} else if timeoutSec > 600 {
		timeoutSec = 600
	}
	promptSID := firstNonEmpty(req.PromptSessionID, req.SessionID, sshPromptSID)
	execCtx, cancelExec := context.WithTimeout(context.Background(), time.Duration(timeoutSec)*time.Second)
	defer cancelExec()
	if promptSID != "" {
		defer m.promptBroker().CancelSession(promptSID)
	}

	eng := m.getEngineOrNil()
	transport := strings.ToLower(strings.TrimSpace(req.Transport))
	var (
		plan       conn.RoutePlan
		plannedReq sshcore.ConnectionRequest
		perr       error
	)
	if req.Connection != nil {
		connReq := normalizeJumpChain(*req.Connection)
		if connReq.PeerNodeID == "" && strings.TrimSpace(req.PeerNodeID) != "" {
			connReq.PeerNodeID = strings.TrimSpace(req.PeerNodeID)
		}
		if transport == "mesh_host_ssh" && !sshcore.IsHostSSHRoute(connReq.PeerRoute) {
			connReq.PeerRoute = sshcore.PeerRouteHostSSH
		}
		if strings.TrimSpace(connReq.PoolLane) == "" {
			connReq.PoolLane = sshcore.PoolLaneBulk
		}
		plan, plannedReq, perr = m.planSSHRequest(execCtx, eng, connReq, req.Transport, conn.StreamKindExec)
	} else {
		sshCfg := *req.SSH
		if strings.TrimSpace(sshCfg.Transport) == "" && req.Transport != "" {
			sshCfg.Transport = req.Transport
		} else if transport == "mesh_host_ssh" && strings.EqualFold(strings.TrimSpace(sshCfg.Transport), "direct") {
			sshCfg.Transport = req.Transport
		}
		if sshCfg.PeerNodeID == "" && strings.TrimSpace(req.PeerNodeID) != "" {
			sshCfg.PeerNodeID = strings.TrimSpace(req.PeerNodeID)
		}
		if strings.TrimSpace(sshCfg.PoolLane) == "" {
			sshCfg.PoolLane = sshcore.PoolLaneBulk
		}
		plan, plannedReq, perr = planSSHConnectConfig(execCtx, m.planner(eng), sshCfg, conn.StreamKindExec)
	}
	if perr != nil {
		return marshalExecScriptResp(ExecScriptResponse{
			OK:       false,
			ExitCode: 255,
			Error:    perr.Error(),
		})
	}
	if len(plan.Candidates) == 0 || plan.Candidates[0].Engine != proto.EngineSSHCore {
		return marshalExecScriptResp(ExecScriptResponse{
			OK:       false,
			ExitCode: 255,
			Error:    conn.ErrNotDialable.Error(),
		})
	}
	pc, err := m.sshPool().Acquire(execCtx, plannedReq, m.sshDialOptions(eng, plannedReq, promptSID))
	if err != nil {
		code := 255
		if execCtx.Err() != nil {
			code = 124
		}
		return marshalExecScriptResp(ExecScriptResponse{
			OK:       false,
			ExitCode: code,
			Error:    err.Error(),
		})
	}
	defer pc.Release()

	sess, err := pc.Client().NewSession()
	if err != nil {
		if shouldInvalidateOnSessionError(pc, err) {
			pc.Invalidate()
		}
		return marshalExecScriptResp(ExecScriptResponse{
			OK:       false,
			ExitCode: 255,
			Error:    err.Error(),
		})
	}
	defer sess.Close()

	stdoutPipe, err := sess.StdoutPipe()
	if err != nil {
		return marshalExecScriptResp(ExecScriptResponse{OK: false, ExitCode: 255, Error: err.Error()})
	}
	stderrPipe, err := sess.StderrPipe()
	if err != nil {
		return marshalExecScriptResp(ExecScriptResponse{OK: false, ExitCode: 255, Error: err.Error()})
	}
	stdinPipe, err := sess.StdinPipe()
	if err != nil {
		return marshalExecScriptResp(ExecScriptResponse{OK: false, ExitCode: 255, Error: err.Error()})
	}
	if err := sess.Start("LC_ALL=C sh -s"); err != nil {
		return marshalExecScriptResp(ExecScriptResponse{OK: false, ExitCode: 255, Error: err.Error()})
	}

	go func() {
		_, _ = io.WriteString(stdinPipe, req.Script)
		if !strings.HasSuffix(req.Script, "\n") {
			_, _ = io.WriteString(stdinPipe, "\n")
		}
		_ = stdinPipe.Close()
	}()

	stopWatch := make(chan struct{})
	defer close(stopWatch)
	go func() {
		select {
		case <-execCtx.Done():
			_ = sess.Close()
		case <-stopWatch:
		}
	}()

	var (
		outBuf        bytes.Buffer
		errBuf        bytes.Buffer
		totalBytes    atomic.Int64
		limitExceeded atomic.Bool
		pumpWG        sync.WaitGroup
	)
	pump := func(dst *bytes.Buffer, rd io.Reader) {
		defer pumpWG.Done()
		buf := make([]byte, 32*1024)
		for {
			n, rerr := rd.Read(buf)
			if n > 0 {
				if totalBytes.Add(int64(n)) > maxInProcessExecOutputBytes {
					limitExceeded.Store(true)
					_ = sess.Close()
					return
				}
				_, _ = dst.Write(buf[:n])
			}
			if rerr != nil {
				return
			}
		}
	}
	pumpWG.Add(2)
	go pump(&outBuf, stdoutPipe)
	go pump(&errBuf, stderrPipe)
	pumpWG.Wait()

	waitErr := sess.Wait()
	if limitExceeded.Load() {
		return marshalExecScriptResp(ExecScriptResponse{
			OK:       false,
			Stdout:   outBuf.String(),
			Stderr:   errBuf.String(),
			ExitCode: 1,
			Error:    "command output exceeded limit",
		})
	}
	if execCtx.Err() != nil {
		return marshalExecScriptResp(ExecScriptResponse{
			OK:       false,
			Stdout:   outBuf.String(),
			Stderr:   errBuf.String(),
			ExitCode: 124,
			Error:    execCtx.Err().Error(),
		})
	}
	if waitErr != nil {
		var ee *ssh.ExitError
		if errors.As(waitErr, &ee) {
			return marshalExecScriptResp(ExecScriptResponse{
				OK:       true,
				Stdout:   outBuf.String(),
				Stderr:   errBuf.String(),
				ExitCode: ee.ExitStatus(),
				Error:    "",
			})
		}
		return marshalExecScriptResp(ExecScriptResponse{
			OK:       false,
			Stdout:   outBuf.String(),
			Stderr:   errBuf.String(),
			ExitCode: 255,
			Error:    waitErr.Error(),
		})
	}
	return marshalExecScriptResp(ExecScriptResponse{
		OK:       true,
		Stdout:   outBuf.String(),
		Stderr:   errBuf.String(),
		ExitCode: 0,
		Error:    "",
	})
}

func (cs *collectorSession) setError(err error) {
	cs.mu.Lock()
	cs.state = "error"
	if err != nil {
		cs.errMsg = err.Error()
	}
	cs.cond.Broadcast()
	cs.mu.Unlock()
}

func (cs *collectorSession) setStopped() {
	cs.mu.Lock()
	if cs.state != "error" {
		cs.state = "stopped"
	}
	cs.cond.Broadcast()
	cs.mu.Unlock()
}

func (m *BridgeManager) PollCollector(handle int64, timeoutMs int) string {
	val, ok := m.collectors.Load(handle)
	if !ok {
		raw, _ := json.Marshal(CollectorPollResponse{State: "stopped"})
		return string(raw)
	}
	cs := val.(*collectorSession)

	deadline := time.Now().Add(time.Duration(timeoutMs) * time.Millisecond)
	cs.mu.Lock()
	for len(cs.lines) == 0 && (cs.prompt == nil || cs.promptDelivered) && cs.state != "error" && cs.state != "stopped" {
		rem := time.Until(deadline)
		if rem <= 0 {
			break
		}
		timer := time.AfterFunc(rem, func() {
			cs.mu.Lock()
			cs.cond.Broadcast()
			cs.mu.Unlock()
		})
		cs.cond.Wait()
		timer.Stop()
		if time.Now().After(deadline) {
			break
		}
	}

	var outPrompt *PromptEvent
	if cs.prompt != nil && !cs.promptDelivered {
		cs.promptDelivered = true
		outPrompt = cs.prompt
	}

	resp := CollectorPollResponse{
		State:  cs.state,
		Prompt: outPrompt,
		Error:  cs.errMsg,
	}
	if len(cs.lines) > 0 {
		resp.Lines = append([]string(nil), cs.lines...)
		cs.lines = cs.lines[:0]
	}
	cs.mu.Unlock()

	raw, _ := json.Marshal(resp)
	return string(raw)
}

func (m *BridgeManager) StopCollector(handle int64) {
	val, ok := m.collectors.LoadAndDelete(handle)
	if !ok {
		return
	}
	cs := val.(*collectorSession)
	cs.cancel()
	cs.mu.Lock()
	sshSes := cs.sshSes
	cs.state = "stopped"
	cs.cond.Broadcast()
	cs.mu.Unlock()
	if sshSes != nil {
		_ = sshSes.Close()
	}
}

// ============================================================================
// Interactive Terminal Sessions (SSH Direct / Jump / Mesh SUBNET_TCP / Mesh PEER_PTY)
// ============================================================================

func (m *BridgeManager) OpenTerminal(reqJSON string) int64 {
	id := m.nextID.Add(1)
	ctx, cancel := context.WithCancel(context.Background())
	th := &terminalHandle{
		ctx:    ctx,
		cancel: cancel,
	}
	th.cond = sync.NewCond(&th.mu)
	m.terminals.Store(id, th)

	var req TerminalOpenRequest
	if err := json.Unmarshal([]byte(reqJSON), &req); err != nil {
		th.pushMeta(TerminalMetaEvent{
			State: "error",
			Error: fmt.Sprintf("终端参数解析失败: %v", err),
		})
		return id
	}
	th.mu.Lock()
	th.pendingCols = req.Cols
	th.pendingRows = req.Rows
	th.mu.Unlock()

	go m.runTerminal(th, req)
	return id
}

func (th *terminalHandle) pushMeta(ev TerminalMetaEvent) {
	th.mu.Lock()
	th.metaQueue = append(th.metaQueue, ev)
	th.cond.Broadcast()
	th.mu.Unlock()
}

func (m *BridgeManager) runTerminal(th *terminalHandle, req TerminalOpenRequest) {
	th.mu.Lock()
	cols := th.pendingCols
	rows := th.pendingRows
	th.mu.Unlock()
	if cols <= 0 {
		cols = 80
	}
	if rows <= 0 {
		rows = 24
	}

	var ts *TerminalSession
	var sshSes *SSHClientSession
	var err error

	transport := strings.ToLower(strings.TrimSpace(req.Transport))
	if transport == "mesh_peer" || req.IsPeerSelfHost {
		eng, eerr := m.getEngine()
		if eerr != nil {
			th.pushMeta(TerminalMetaEvent{State: "error", Error: eerr.Error()})
			return
		}
		var connPeerID string
		if req.Connection != nil {
			connPeerID = req.Connection.PeerNodeID
		}
		peerID := firstNonEmpty(req.PeerNodeID, req.SSH.PeerNodeID, connPeerID)
		ptySID := firstNonEmpty(req.PTYSessionID, req.SessionID)
		resumeAt := req.ReceivedBytes
		if resumeAt == 0 {
			resumeAt = req.ResumeOffset
		}
		ts, err = eng.OpenPeerPTYWithOptions(th.ctx, peerID, cols, rows, req.Term, ptySID, resumeAt)
		if err != nil {
			if th.ctx.Err() == nil {
				th.pushMeta(TerminalMetaEvent{
					State:        "error",
					PTYSessionID: sanitizeMobilePTYSessionID(ptySID),
					Error:        err.Error(),
				})
			}
			return
		}
	} else {
		eng := m.getEngineOrNil()
		if req.Connection != nil {
			connReq := normalizeJumpChain(*req.Connection)
			if connReq.PeerNodeID == "" && strings.TrimSpace(req.PeerNodeID) != "" {
				connReq.PeerNodeID = strings.TrimSpace(req.PeerNodeID)
			}
			if transport == "mesh_host_ssh" && !sshcore.IsHostSSHRoute(connReq.PeerRoute) {
				connReq.PeerRoute = sshcore.PeerRouteHostSSH
			}
			plan, plannedReq, perr := m.planSSHRequest(th.ctx, eng, connReq, req.Transport, conn.StreamKindPTY)
			if perr != nil {
				err = perr
			} else if len(plan.Candidates) == 0 || plan.Candidates[0].Engine != proto.EngineSSHCore {
				err = conn.ErrNotDialable
			} else {
				promptSID := firstNonEmpty(req.PromptSessionID, req.SessionID, req.SSH.PromptSessionID)
				sshSes, err = func() (*SSHClientSession, error) {
					if promptSID != "" {
						defer m.promptBroker().CancelSession(promptSID)
					}
					pc, aerr := m.sshPool().Acquire(th.ctx, plannedReq, m.sshDialOptions(eng, plannedReq, promptSID))
					if aerr != nil {
						return nil, aerr
					}
					return &SSHClientSession{
						pooled:   pc,
						client:   pc.Client(),
						closedCh: make(chan struct{}),
					}, nil
				}()
			}
		} else {
			if eng == nil {
				th.pushMeta(TerminalMetaEvent{State: "error", Error: "移动桥接引擎尚未初始化"})
				return
			}
			sshCfg := req.SSH
			if sshCfg.Transport == "" {
				sshCfg.Transport = req.Transport
			}
			if sshCfg.PeerNodeID == "" && req.PeerNodeID != "" {
				sshCfg.PeerNodeID = req.PeerNodeID
			}
			plan, plannedReq, perr := planSSHConnectConfig(th.ctx, m.planner(eng), sshCfg, conn.StreamKindPTY)
			if perr != nil {
				err = perr
			} else if len(plan.Candidates) == 0 || plan.Candidates[0].Engine != proto.EngineSSHCore {
				err = fmt.Errorf("%w: 不支持的传输模式 %q", ErrInvalidConfig, sshCfg.Transport)
			} else {
				callerSID := firstNonEmpty(sshCfg.PromptSessionID, req.PromptSessionID, req.SessionID)
				promptSID := callerSID
				if promptSID == "" {
					promptSID = "term-" + uuid.NewString()
				}
				sshSes, err = func() (*SSHClientSession, error) {
					stopWatch := m.watchHostKeyPrompts(promptSID, func(ev PromptEvent) {
						evCopy := ev
						th.pushMeta(TerminalMetaEvent{State: "prompt", Prompt: &evCopy})
					}, nil)
					defer func() {
						m.promptBroker().CancelSession(promptSID)
						stopWatch()
					}()
					return connectSSHWithPlan(
						th.ctx,
						m.sshPool(),
						sshCfg,
						plan,
						plannedReq,
						eng.TrustStore(),
						m.promptBroker(),
						promptSID,
						callerSID != "",
						eng.DialSubnetTCP,
						eng.DialHostSSH,
					)
				}()
			}
		}
		if err != nil {
			if th.ctx.Err() == nil {
				th.pushMeta(TerminalMetaEvent{State: "error", Error: err.Error()})
			}
			return
		}

		th.mu.Lock()
		if th.pendingCols > 0 && th.pendingRows > 0 {
			cols = th.pendingCols
			rows = th.pendingRows
		}
		th.mu.Unlock()

		ts, err = sshSes.OpenPTY(th.ctx, cols, rows, req.Term)
		if err != nil {
			_ = sshSes.Close()
			if th.ctx.Err() == nil {
				th.pushMeta(TerminalMetaEvent{State: "error", Error: err.Error()})
			}
			return
		}
	}

	th.mu.Lock()
	if th.closed {
		th.mu.Unlock()
		_ = ts.Close()
		if sshSes != nil {
			_ = sshSes.Close()
		}
		return
	}
	th.termSess = ts
	th.sshSes = sshSes
	latestCols, latestRows := th.pendingCols, th.pendingRows
	initialLink := ts.SetOnLinkChange(func(nextLink proto.LinkType) {
		th.pushMeta(TerminalMetaEvent{
			State:         "link_changed",
			LinkType:      nextLink,
			PTYSessionID:  ts.PTYSessionID(),
			Resumed:       ts.Resumed(),
			ReceivedBytes: ts.ReceivedBytes(),
		})
		ts.Wake()
	})
	if initialLink == "" && sshSes != nil {
		initialLink = sshSes.MeshLinkType()
	}
	th.metaQueue = append(th.metaQueue, TerminalMetaEvent{
		State:         "connected",
		LinkType:      initialLink,
		PTYSessionID:  ts.PTYSessionID(),
		Resumed:       ts.Resumed(),
		ReceivedBytes: ts.ReceivedBytes(),
	})
	if initialDenied := ts.SetOnControlDenied(func(ctrl proto.PTYControlPayload) {
		th.pushMeta(TerminalMetaEvent{
			State:         "control_denied",
			PTYSessionID:  ts.PTYSessionID(),
			Resumed:       ts.Resumed(),
			ReceivedBytes: ts.ReceivedBytes(),
			Error:         formatPTYControlDeniedError(ctrl),
		})
		ts.Wake()
	}); initialDenied != nil {
		th.metaQueue = append(th.metaQueue, TerminalMetaEvent{
			State:         "control_denied",
			PTYSessionID:  ts.PTYSessionID(),
			Resumed:       ts.Resumed(),
			ReceivedBytes: ts.ReceivedBytes(),
			Error:         formatPTYControlDeniedError(*initialDenied),
		})
	}
	th.cond.Broadcast()
	th.mu.Unlock()

	if latestCols > 0 && latestRows > 0 && (latestCols != cols || latestRows != rows) {
		_ = ts.Resize(latestCols, latestRows)
	}
}

// ReadTerminal returns:
//
//	kind = 0: timeout (no bytes or metadata yet)
//	kind = 1: raw PTY output bytes
//	kind = 2: JSON metadata event (connected, prompt, exited, error)
func (m *BridgeManager) ReadTerminal(handle int64, timeoutMs int) (kind int, data []byte, metaJSON string) {
	val, ok := m.terminals.Load(handle)
	if !ok {
		raw, _ := json.Marshal(TerminalMetaEvent{State: "exited", ExitCode: 0})
		return 2, nil, string(raw)
	}
	th := val.(*terminalHandle)

	deadline := time.Now().Add(time.Duration(timeoutMs) * time.Millisecond)

	th.mu.Lock()
	for len(th.metaQueue) == 0 && th.termSess == nil && !th.closed {
		rem := time.Until(deadline)
		if rem <= 0 {
			th.mu.Unlock()
			return 0, nil, ""
		}
		timer := time.AfterFunc(rem, func() {
			th.mu.Lock()
			th.cond.Broadcast()
			th.mu.Unlock()
		})
		th.cond.Wait()
		timer.Stop()
		if time.Now().After(deadline) {
			break
		}
	}

	if len(th.metaQueue) > 0 {
		ev := th.metaQueue[0]
		th.metaQueue = th.metaQueue[1:]
		th.mu.Unlock()
		raw, _ := json.Marshal(ev)
		return 2, nil, string(raw)
	}

	ts := th.termSess
	closed := th.closed
	th.mu.Unlock()

	if closed && ts == nil {
		raw, _ := json.Marshal(TerminalMetaEvent{State: "exited", ExitCode: 0})
		return 2, nil, string(raw)
	}
	if ts == nil {
		return 0, nil, ""
	}

	rem := time.Until(deadline)
	if rem < 0 {
		rem = 0
	}
	chunk, exited, exitCode, rerr := ts.ReadChunk(32*1024, rem)
	if len(chunk) > 0 {
		return 1, chunk, ""
	}
	if exited {
		ev := TerminalMetaEvent{
			State:         "exited",
			PTYSessionID:  ts.PTYSessionID(),
			Resumed:       ts.Resumed(),
			ReceivedBytes: ts.ReceivedBytes(),
			ExitCode:      exitCode,
		}
		if rerr != nil {
			ev.Error = rerr.Error()
		}
		raw, _ := json.Marshal(ev)
		return 2, nil, string(raw)
	}

	// Check if a meta event arrived while waiting
	th.mu.Lock()
	if len(th.metaQueue) > 0 {
		ev := th.metaQueue[0]
		th.metaQueue = th.metaQueue[1:]
		th.mu.Unlock()
		raw, _ := json.Marshal(ev)
		return 2, nil, string(raw)
	}
	th.mu.Unlock()
	return 0, nil, ""
}

func (m *BridgeManager) WriteTerminal(handle int64, data []byte) error {
	val, ok := m.terminals.Load(handle)
	if !ok {
		return errors.New("terminal session not found")
	}
	th := val.(*terminalHandle)
	th.mu.Lock()
	ts := th.termSess
	th.mu.Unlock()
	if ts == nil {
		return errors.New("terminal session still connecting")
	}
	_, err := ts.Write(data)
	return err
}

func (m *BridgeManager) ResizeTerminal(handle int64, cols, rows int) error {
	if cols <= 0 || rows <= 0 {
		return nil
	}
	val, ok := m.terminals.Load(handle)
	if !ok {
		return errors.New("terminal session not found")
	}
	th := val.(*terminalHandle)
	th.mu.Lock()
	th.pendingCols = cols
	th.pendingRows = rows
	ts := th.termSess
	th.mu.Unlock()
	if ts == nil {
		return nil
	}
	return ts.Resize(cols, rows)
}

func (m *BridgeManager) CloseTerminal(handle int64) {
	val, ok := m.terminals.LoadAndDelete(handle)
	if !ok {
		return
	}
	th := val.(*terminalHandle)
	th.cancel()
	th.mu.Lock()
	th.closed = true
	ts := th.termSess
	sshSes := th.sshSes
	th.cond.Broadcast()
	th.mu.Unlock()

	if ts != nil {
		_ = ts.Close()
	}
	if sshSes != nil {
		_ = sshSes.Close()
	}
}

// DetachTerminal closes the local terminal stream handle without sending PTYFrameClose so the
// remote 12-hour managedPTYSession remains alive for reattach using (ptySessionId, receivedBytes).
func (m *BridgeManager) DetachTerminal(handle int64) (string, uint64, error) {
	val, ok := m.terminals.LoadAndDelete(handle)
	if !ok {
		return "", 0, errors.New("terminal session not found")
	}
	th := val.(*terminalHandle)
	th.mu.Lock()
	th.closed = true
	ts := th.termSess
	sshSes := th.sshSes
	th.cond.Broadcast()
	th.mu.Unlock()

	var sid string
	var rx uint64
	if ts != nil {
		sid = ts.PTYSessionID()
		rx = ts.ReceivedBytes()
		_ = ts.Detach()
	}
	th.cancel()
	if ts != nil && rx == 0 {
		rx = ts.ReceivedBytes()
	}
	if sshSes != nil {
		_ = sshSes.Close()
	}
	return sid, rx, nil
}
