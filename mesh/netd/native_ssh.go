package netd

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"net"
	"net/http"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"time"

	"sshmon/mesh/conn"
	"sshmon/mesh/conn/bypass"

	"sshmon/mesh/proto"
	"sshmon/mesh/sshcore"
)

const sshTicketTTL = 60 * time.Second

type sshSessionTicket struct {
	Token                 string
	Kind                  string // "pty" | "sftp" | "monitor" | "exec"
	Connection            sshcore.ConnectionRequest
	Script                string
	BasicScript           string
	SlowScript            string
	DetailInitiallyActive bool
	Cols                  int
	Rows                  int
	Term                  string
	PromptSessionID       string
	TimeoutSeconds        int
	ExpiresAt             time.Time
}

// NativeSSHManager owns the daemon's multiplexed SSH pool, port forward manager,
// unified mesh/conn runtime (trust store, prompt broker, planner, lifecycle),
// and single-use session ticket store.
type NativeSSHManager struct {
	pool      *sshcore.Pool
	forwards  *sshcore.ForwardManager
	prompts   *conn.Broker
	trust     *conn.FileTrustStore
	planner   *conn.RoutePlanner
	lifecycle *conn.SessionLifecycle
	poller    *LegacyPromptPoller

	directDialOverride func(ctx context.Context, addr string) (net.Conn, error)
	tcpDialOverride    func(ctx context.Context, network, addr string, opts bypass.DialOptions) (net.Conn, bypass.Bound, error)

	ticketMu sync.Mutex
	tickets  map[string]*sshSessionTicket
}

// NewNativeSSHManager initializes a standalone NativeSSHManager with an in-memory trust store.
func NewNativeSSHManager() *NativeSSHManager {
	return newNativeSSHManager("", conn.PlannerConfig{})
}

func newDaemonNativeSSHManager(d *Daemon) *NativeSSHManager {
	if d == nil {
		return NewNativeSSHManager()
	}
	return newNativeSSHManager(d.cfg.StateDir, conn.PlannerConfig{
		Preferences: d.ConnPreferences,
		SelfNodeID: func() string {
			d.stateMu.RLock()
			defer d.stateMu.RUnlock()
			if d.identity == nil {
				return ""
			}
			return d.identity.NodeID
		},
		PeerLookup: d.PeerRouteState,
	})
}

func newNativeSSHManager(stateDir string, plannerCfg conn.PlannerConfig) *NativeSSHManager {
	pool := sshcore.NewPool()
	var trust *conn.FileTrustStore
	if dir := strings.TrimSpace(stateDir); dir != "" {
		khPath := filepath.Join(dir, "known_hosts")
		var err error
		trust, err = conn.NewFileTrustStore(khPath)
		if err != nil {
			log.Printf("netd: warning: initialize known_hosts trust store %s: %v (falling back to in-memory)", khPath, err)
		}
	}
	if trust == nil {
		trust, _ = conn.NewFileTrustStore("", conn.WithUserKnownHostsPath(""))
	}

	caps := platformCaps()
	plannerCfg.Caps = caps
	if caps.OpenSSH && plannerCfg.SSHConfig == nil {
		plannerCfg.SSHConfig = conn.NewOpenSSHConfigResolver()
	}

	lifecycle := conn.NewLifecycle(conn.LifecycleConfig{
		OnSleep: func() {
			pool.SetKeepalivePaused(true)
		},
		OnWake: func() {
			pool.SetKeepalivePaused(false)
			pool.TriggerProbeNow()
		},
		OnNetworkChanged: func() {
			pool.TriggerProbeNow()
		},
	})
	prompts := conn.NewPromptBroker()

	return &NativeSSHManager{
		pool:      pool,
		forwards:  sshcore.NewForwardManager(pool, sshcore.WithForwardReconnectPolicy(lifecycle.ForwardReconnectPolicy())),
		prompts:   prompts,
		trust:     trust,
		planner:   conn.NewPlanner(plannerCfg),
		lifecycle: lifecycle,
		poller:    NewLegacyPromptPoller(prompts),
		tickets:   make(map[string]*sshSessionTicket),
	}
}

// Trust returns the unified FileTrustStore owned by this manager.
func (m *NativeSSHManager) Trust() *conn.FileTrustStore {
	if m == nil {
		return nil
	}
	return m.trust
}

// Prompts returns the unified interactive prompt Broker owned by this manager.
func (m *NativeSSHManager) Prompts() *conn.Broker {
	if m == nil {
		return nil
	}
	return m.prompts
}

// Planner returns the unified RoutePlanner owned by this manager.
func (m *NativeSSHManager) Planner() *conn.RoutePlanner {
	if m == nil {
		return nil
	}
	return m.planner
}

// Lifecycle returns the unified SessionLifecycle owned by this manager.
func (m *NativeSSHManager) Lifecycle() *conn.SessionLifecycle {
	if m == nil {
		return nil
	}
	return m.lifecycle
}

// Pool returns the multiplexed sshcore.Pool owned by this manager.
func (m *NativeSSHManager) Pool() *sshcore.Pool {
	if m == nil {
		return nil
	}
	return m.pool
}

// Close shuts down prompt brokering, lifecycle timers, active tunnels, pooled SSH connections, and pending tickets.
func (m *NativeSSHManager) Close() {
	if m == nil {
		return
	}
	if m.poller != nil {
		m.poller.Close()
	}
	if m.prompts != nil {
		m.prompts.Close()
	}
	if m.lifecycle != nil {
		m.lifecycle.Close()
	}
	if m.forwards != nil {
		m.forwards.CloseAll()
	}
	if m.pool != nil {
		m.pool.Close()
	}
	m.ticketMu.Lock()
	m.tickets = make(map[string]*sshSessionTicket)
	m.ticketMu.Unlock()
}

func (d *Daemon) existingNativeSSH() *NativeSSHManager {
	if d == nil {
		return nil
	}
	d.sshManagerMu.Lock()
	mgr := d.sshManager
	d.sshManagerMu.Unlock()
	return mgr
}

// NativeSSH returns the daemon's NativeSSHManager (initializes lazily if nil).
func (d *Daemon) NativeSSH() *NativeSSHManager {
	if d == nil {
		return NewNativeSSHManager()
	}
	d.sshManagerMu.Lock()
	defer d.sshManagerMu.Unlock()
	if d.sshManager == nil {
		d.sshManager = newDaemonNativeSSHManager(d)
	}
	return d.sshManager
}

// DialPeerSubnetTCP opens a fail-closed Mesh SUBNET_TCP stream to targetAddr via peerNodeID
// and adapts it to a standard net.Conn for sshcore.
func (d *Daemon) DialPeerSubnetTCP(ctx context.Context, peerNodeID, targetAddr string) (net.Conn, error) {
	peerID := strings.TrimSpace(peerNodeID)
	target := strings.TrimSpace(targetAddr)
	if peerID == "" || target == "" {
		return nil, errors.New("peerNodeId and target address are required")
	}
	qstream, _, err := d.OpenPeerStream(ctx, peerID, proto.StreamOpenRequest{
		Kind:   proto.StreamSubnetTCP,
		Target: target,
	})
	if err != nil {
		return nil, err
	}
	return &peerSubnetNetConn{
		trackedStream: qstream,
		localAddr:     meshNetAddr("mesh-local"),
		remoteAddr:    meshNetAddr(peerID + "->" + target),
	}, nil
}

// DialPeerHostSSH opens a fail-closed Mesh HOST_SSH stream directly to peerNodeID's local
// loopback SSHD (configured by peerNodeID's own self-policy) and adapts it to net.Conn.
func (d *Daemon) DialPeerHostSSH(ctx context.Context, peerNodeID string) (net.Conn, error) {
	peerID := strings.TrimSpace(peerNodeID)
	if peerID == "" {
		return nil, errors.New("peerNodeId is required")
	}
	qstream, _, err := d.OpenPeerStream(ctx, peerID, proto.StreamOpenRequest{
		Kind: proto.StreamHostSSH,
	})
	if err != nil {
		return nil, err
	}
	return &peerSubnetNetConn{
		trackedStream: qstream,
		localAddr:     meshNetAddr("mesh-local:0"),
		remoteAddr:    meshNetAddr(net.JoinHostPort(sshcore.HostSSHKnownHostAlias(peerID), "22")),
	}, nil
}

type meshNetAddr string

func (a meshNetAddr) Network() string { return "mesh-quic" }
func (a meshNetAddr) String() string  { return string(a) }

type peerSubnetNetConn struct {
	*trackedStream
	localAddr  net.Addr
	remoteAddr net.Addr
}

func (c *peerSubnetNetConn) LocalAddr() net.Addr  { return c.localAddr }
func (c *peerSubnetNetConn) RemoteAddr() net.Addr { return c.remoteAddr }
func (c *peerSubnetNetConn) MeshLinkType() string {
	if c == nil || c.trackedStream == nil {
		return ""
	}
	return string(c.trackedStream.LinkType())
}

func (d *Daemon) sshDialOptions(req sshcore.ConnectionRequest, promptSessionID string) sshcore.DialOptions {
	mgr := d.NativeSSH()
	cfg := conn.NetDialerConfig{
		MeshSubnet:  d.DialPeerSubnetTCP,
		MeshHostSSH: d.DialPeerHostSSH,
	}
	if override := mgr.tcpDialOverride; override != nil {
		cfg.TCP = override
	} else if override := mgr.directDialOverride; override != nil {
		// Unit tests: route every TCP dial (bypassed or not) through the in-memory network.
		cfg.TCP = func(ctx context.Context, _, addr string, _ bypass.DialOptions) (net.Conn, bypass.Bound, error) {
			c, err := override(ctx, addr)
			return c, bypass.Bound{}, err
		}
	}
	opts := sshcore.DialOptions{Transport: conn.NewNetDialer(cfg).Transport()}
	sid := strings.TrimSpace(promptSessionID)
	interactive := sid != ""
	var broker conn.PromptBroker
	if interactive && mgr.prompts != nil {
		broker = mgr.prompts
		opts.Broker = mgr.prompts
		opts.PromptSessionID = sid
	}

	store := mgr.trust
	if khPath := strings.TrimSpace(req.KnownHostsPath); khPath != "" {
		expanded := sshcore.ExpandPath(khPath)
		if store == nil || store.Path() == "" || filepath.Clean(store.Path()) != filepath.Clean(expanded) {
			custom, err := conn.NewFileTrustStore(khPath)
			if err != nil {
				opts.HostKeyCallback = func(context.Context, sshcore.HostKeyCheckInfo) error {
					return err
				}
				return opts
			}
			store = custom
		}
	}
	if store != nil {
		opts.HostKeyCallback = store.HostKeyCallbackForRequest(req, broker, sid, interactive)
	}
	return opts
}

func (m *NativeSSHManager) createTicket(t *sshSessionTicket) (string, time.Time, error) {
	var raw [32]byte
	if _, err := rand.Read(raw[:]); err != nil {
		return "", time.Time{}, fmt.Errorf("generate ticket token: %w", err)
	}
	tok := hex.EncodeToString(raw[:])
	now := time.Now()
	exp := now.Add(sshTicketTTL)
	t.Token = tok
	t.ExpiresAt = exp

	m.ticketMu.Lock()
	for k, existing := range m.tickets {
		if now.After(existing.ExpiresAt) {
			delete(m.tickets, k)
		}
	}
	m.tickets[tok] = t
	m.ticketMu.Unlock()
	return tok, exp, nil
}

func (m *NativeSSHManager) consumeTicket(token string, expectedKind string) (*sshSessionTicket, error) {
	tok := strings.TrimSpace(token)
	if tok == "" {
		return nil, errors.New("ticket query parameter is required")
	}
	now := time.Now()
	m.ticketMu.Lock()
	t, ok := m.tickets[tok]
	if ok {
		delete(m.tickets, tok)
	}
	for k, existing := range m.tickets {
		if now.After(existing.ExpiresAt) {
			delete(m.tickets, k)
		}
	}
	m.ticketMu.Unlock()

	if !ok {
		return nil, errors.New("invalid or already consumed SSH ticket")
	}
	if now.After(t.ExpiresAt) {
		return nil, errors.New("SSH ticket expired")
	}
	if expectedKind != "" && t.Kind != expectedKind {
		return nil, fmt.Errorf("SSH ticket kind mismatch: expected %s, got %s", expectedKind, t.Kind)
	}
	return t, nil
}

func (d *Daemon) registerNativeSSHRoutes(mux *http.ServeMux) {
	mux.HandleFunc("/v1/ssh/test", d.handleSSHTest)
	mux.HandleFunc("/v1/ssh/keygen", d.handleSSHKeygen)
	mux.HandleFunc("/v1/ssh/deploy-key", d.handleSSHDeployKey)
	mux.HandleFunc("/v1/ssh/rtt", d.handleSSHRTT)
	mux.HandleFunc("/v1/ssh/cwd", d.handleSSHCWD)
	mux.HandleFunc("/v1/ssh/agents", d.handleSSHAgents)
	mux.HandleFunc("/v1/ssh/forwards/sync", d.handleSSHForwardsSync)
	mux.HandleFunc("/v1/ssh/forwards/status", d.handleSSHForwardsStatus)
	mux.HandleFunc("/v1/ssh/disconnect", d.handleSSHDisconnect)
	mux.HandleFunc("/v1/ssh/ticket", d.handleSSHTicket)
	mux.HandleFunc("/v1/ssh/prompts/poll", d.handleSSHPromptsPoll)
	mux.HandleFunc("/v1/ssh/prompts/respond", d.handleSSHPromptsRespond)

	// Hijacked native SSH stream bridges
	mux.HandleFunc("/v1/ssh/bridge/pty", d.handleBridgeSSHPTY)
	mux.HandleFunc("/v1/ssh/bridge/sftp", d.handleBridgeSSHSFTP)
	mux.HandleFunc("/v1/ssh/bridge/monitor", d.handleBridgeSSHMonitor)
	mux.HandleFunc("/v1/ssh/bridge/exec", d.handleBridgeSSHExec)
}

func (d *Daemon) handleSSHTest(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeControlError(w, http.StatusMethodNotAllowed, errors.New("method not allowed"))
		return
	}
	var raw json.RawMessage
	if err := decodeControlBody(r, &raw); err != nil {
		writeControlError(w, http.StatusBadRequest, err)
		return
	}
	var env struct {
		Connection      *sshcore.ConnectionRequest `json:"connection"`
		PromptSessionID string                     `json:"promptSessionId"`
		SessionID       string                     `json:"sessionId"`
		TimeoutSeconds  int                        `json:"timeoutSeconds"`
	}
	if err := json.Unmarshal(raw, &env); err != nil {
		writeControlError(w, http.StatusBadRequest, err)
		return
	}
	var connReq sshcore.ConnectionRequest
	if env.Connection != nil {
		connReq = *env.Connection
	} else if err := json.Unmarshal(raw, &connReq); err != nil {
		writeControlError(w, http.StatusBadRequest, err)
		return
	}
	if env.TimeoutSeconds > 0 && connReq.TimeoutSeconds <= 0 {
		connReq.TimeoutSeconds = env.TimeoutSeconds
	}
	sid := strings.TrimSpace(env.PromptSessionID)
	if sid == "" {
		sid = strings.TrimSpace(env.SessionID)
	}
	if sid != "" {
		defer d.NativeSSH().prompts.CancelSession(sid)
	}

	_, planned, err := d.planSSHConnection(r.Context(), connReq, conn.StreamKindPTY)
	if err != nil {
		if errors.Is(err, conn.ErrRouteUnavailable) {
			writeControlJSON(w, http.StatusOK, sshcore.ProbeReport{
				OK:                   false,
				FailedStage:          "route",
				Error:                err.Error(),
				AvailableAuthMethods: []string{},
				Stages: []sshcore.ProbeStage{{
					Name:   "route",
					Label:  "路由规划",
					Status: "failed",
					Detail: err.Error(),
				}},
			})
			return
		}
		writeControlError(w, http.StatusBadRequest, err)
		return
	}
	report := sshcore.TestConnection(r.Context(), planned, d.sshDialOptions(planned, sid))
	writeControlJSON(w, http.StatusOK, report)
}

func (d *Daemon) handleSSHKeygen(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeControlError(w, http.StatusMethodNotAllowed, errors.New("method not allowed"))
		return
	}
	var req struct {
		Comment   string `json:"comment"`
		SavePath  string `json:"savePath"`
		Overwrite bool   `json:"overwrite"`
	}
	if err := decodeControlBody(r, &req); err != nil {
		writeControlError(w, http.StatusBadRequest, err)
		return
	}
	pair, err := sshcore.GenerateEd25519KeyPair(req.Comment, req.SavePath, req.Overwrite)
	if err != nil {
		writeControlError(w, http.StatusBadRequest, err)
		return
	}
	writeControlJSON(w, http.StatusOK, pair)
}

func (d *Daemon) handleSSHDeployKey(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeControlError(w, http.StatusMethodNotAllowed, errors.New("method not allowed"))
		return
	}
	var req struct {
		Connection      sshcore.ConnectionRequest `json:"connection"`
		PublicKey       string                    `json:"publicKey"`
		PublicKeyLine   string                    `json:"publicKeyLine"`
		PromptSessionID string                    `json:"promptSessionId"`
		SessionID       string                    `json:"sessionId"`
	}
	if err := decodeControlBody(r, &req); err != nil {
		writeControlError(w, http.StatusBadRequest, err)
		return
	}
	pubLine := strings.TrimSpace(req.PublicKey)
	if pubLine == "" {
		pubLine = strings.TrimSpace(req.PublicKeyLine)
	}
	sid := strings.TrimSpace(req.PromptSessionID)
	if sid == "" {
		sid = strings.TrimSpace(req.SessionID)
	}
	if sid != "" {
		defer d.NativeSSH().prompts.CancelSession(sid)
	}

	_, planned, err := d.planSSHConnection(r.Context(), req.Connection, conn.StreamKindPTY)
	if err != nil {
		if errors.Is(err, conn.ErrRouteUnavailable) {
			writeControlJSON(w, http.StatusOK, sshcore.DeployKeyResult{
				OK:      false,
				Message: err.Error(),
			})
			return
		}
		writeControlError(w, http.StatusBadRequest, err)
		return
	}
	res, _ := sshcore.DeployPublicKeyWithPool(r.Context(), d.NativeSSH().pool, planned, pubLine, d.sshDialOptions(planned, sid))
	writeControlJSON(w, http.StatusOK, res)
}

func (d *Daemon) handleSSHRTT(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeControlError(w, http.StatusMethodNotAllowed, errors.New("method not allowed"))
		return
	}
	var req struct {
		ServerID  string `json:"serverId"`
		TimeoutMs int    `json:"timeoutMs"`
	}
	if err := decodeControlBody(r, &req); err != nil {
		writeControlError(w, http.StatusBadRequest, err)
		return
	}
	sid := strings.TrimSpace(req.ServerID)
	if sid == "" {
		writeControlError(w, http.StatusBadRequest, errors.New("serverId is required"))
		return
	}
	timeout := 5 * time.Second
	if req.TimeoutMs > 0 {
		timeout = time.Duration(req.TimeoutMs) * time.Millisecond
		if timeout > 30*time.Second {
			timeout = 30 * time.Second
		}
	}

	rttMs, err := d.NativeSSH().pool.MeasureRTT(r.Context(), sid, timeout)
	if err != nil {
		writeControlJSON(w, http.StatusOK, map[string]any{
			"ok":       false,
			"serverId": sid,
			"rttMs":    int64(0),
			"error":    err.Error(),
		})
		return
	}
	writeControlJSON(w, http.StatusOK, map[string]any{
		"ok":       true,
		"serverId": sid,
		"rttMs":    rttMs,
		"error":    "",
	})
}

func (d *Daemon) handleSSHCWD(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeControlError(w, http.StatusMethodNotAllowed, errors.New("method not allowed"))
		return
	}
	var req struct {
		ServerID string `json:"serverId"`
	}
	if err := decodeControlBody(r, &req); err != nil {
		writeControlError(w, http.StatusBadRequest, err)
		return
	}
	sid := strings.TrimSpace(req.ServerID)
	if sid == "" {
		writeControlError(w, http.StatusBadRequest, errors.New("serverId is required"))
		return
	}
	cwd, err := sshcore.ProbeInteractiveCWD(r.Context(), d.NativeSSH().pool, sid)
	if err != nil {
		writeControlJSON(w, http.StatusOK, map[string]any{
			"ok":       false,
			"serverId": sid,
			"cwd":      "",
			"error":    err.Error(),
		})
		return
	}
	writeControlJSON(w, http.StatusOK, map[string]any{
		"ok":       true,
		"serverId": sid,
		"cwd":      cwd,
		"error":    "",
	})
}

func (d *Daemon) handleSSHAgents(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		writeControlError(w, http.StatusMethodNotAllowed, errors.New("method not allowed"))
		return
	}
	agents := sshcore.DiscoverAgentSockets()
	if agents == nil {
		agents = []sshcore.AgentSocketCandidate{}
	}
	writeControlJSON(w, http.StatusOK, map[string]any{
		"ok":     true,
		"agents": agents,
	})
}

func (d *Daemon) handleSSHForwardsSync(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeControlError(w, http.StatusMethodNotAllowed, errors.New("method not allowed"))
		return
	}
	var req struct {
		ServerID        string                     `json:"serverId"`
		Connection      *sshcore.ConnectionRequest `json:"connection"`
		Rules           []sshcore.PortForwardRule  `json:"rules"`
		PromptSessionID string                     `json:"promptSessionId"`
		SessionID       string                     `json:"sessionId"`
	}
	if err := decodeControlBody(r, &req); err != nil {
		writeControlError(w, http.StatusBadRequest, err)
		return
	}
	sid := strings.TrimSpace(req.ServerID)
	if sid == "" && req.Connection != nil {
		sid = strings.TrimSpace(req.Connection.ServerID)
	}
	if sid == "" {
		writeControlError(w, http.StatusBadRequest, errors.New("serverId is required"))
		return
	}
	promptSID := strings.TrimSpace(req.PromptSessionID)
	if promptSID == "" {
		promptSID = strings.TrimSpace(req.SessionID)
	}
	if promptSID != "" {
		defer d.NativeSSH().prompts.CancelSession(promptSID)
	}

	var connReq sshcore.ConnectionRequest
	var plannedPtr *sshcore.ConnectionRequest
	if req.Connection != nil {
		rawConn := *req.Connection
		if strings.TrimSpace(rawConn.ServerID) == "" {
			rawConn.ServerID = sid
		}
		_, planned, err := d.planSSHConnection(r.Context(), rawConn, conn.StreamKindPTY)
		if err != nil {
			if errors.Is(err, conn.ErrRouteUnavailable) {
				writeControlJSON(w, http.StatusOK, map[string]any{
					"ok":       false,
					"serverId": sid,
					"statuses": []sshcore.PortForwardStatus{},
					"error":    err.Error(),
				})
				return
			}
			writeControlError(w, http.StatusBadRequest, err)
			return
		}
		connReq = planned
		plannedPtr = &connReq
	}
	statuses, err := d.NativeSSH().forwards.SyncForwards(r.Context(), sid, plannedPtr, req.Rules, d.sshDialOptions(connReq, promptSID))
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
	writeControlJSON(w, http.StatusOK, resp)
}

func (d *Daemon) handleSSHForwardsStatus(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		writeControlError(w, http.StatusMethodNotAllowed, errors.New("method not allowed"))
		return
	}
	sid := strings.TrimSpace(r.URL.Query().Get("serverId"))
	statuses := d.NativeSSH().forwards.ListForwards(sid)
	if statuses == nil {
		statuses = []sshcore.PortForwardStatus{}
	}
	writeControlJSON(w, http.StatusOK, map[string]any{
		"ok":       true,
		"serverId": sid,
		"statuses": statuses,
	})
}

func (d *Daemon) handleSSHDisconnect(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeControlError(w, http.StatusMethodNotAllowed, errors.New("method not allowed"))
		return
	}
	var req struct {
		ServerID string `json:"serverId"`
	}
	if err := decodeControlBody(r, &req); err != nil {
		writeControlError(w, http.StatusBadRequest, err)
		return
	}
	sid := strings.TrimSpace(req.ServerID)
	if sid == "" {
		writeControlError(w, http.StatusBadRequest, errors.New("serverId is required"))
		return
	}
	mgr := d.NativeSSH()
	mgr.forwards.CloseServer(sid)
	closed := mgr.pool.Disconnect(sid)
	writeControlJSON(w, http.StatusOK, map[string]any{
		"ok":     true,
		"closed": closed,
	})
}

func (d *Daemon) handleSSHTicket(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeControlError(w, http.StatusMethodNotAllowed, errors.New("method not allowed"))
		return
	}
	var req struct {
		Kind                  string                    `json:"kind"`
		Connection            sshcore.ConnectionRequest `json:"connection"`
		Script                string                    `json:"script"`
		BasicScript           string                    `json:"basicScript"`
		SlowScript            string                    `json:"slowScript"`
		DetailInitiallyActive bool                      `json:"detailInitiallyActive"`
		Cols                  int                       `json:"cols"`
		Rows                  int                       `json:"rows"`
		Term                  string                    `json:"term"`
		PromptSessionID       string                    `json:"promptSessionId"`
		SessionID             string                    `json:"sessionId"`
		TimeoutSeconds        int                       `json:"timeoutSeconds"`
	}
	if err := decodeControlBody(r, &req); err != nil {
		writeControlError(w, http.StatusBadRequest, err)
		return
	}
	kind := strings.TrimSpace(req.Kind)
	var streamKind conn.StreamKind
	switch kind {
	case "pty":
		streamKind = conn.StreamKindPTY
	case "sftp":
		streamKind = conn.StreamKindSFTP
	case "monitor":
		streamKind = conn.StreamKindMonitor
	case "exec":
		streamKind = conn.StreamKindExec
	default:
		writeControlError(w, http.StatusBadRequest, fmt.Errorf("unsupported ticket kind %q", kind))
		return
	}
	if sshcore.IsHostSSHRoute(req.Connection.PeerRoute) {
		if strings.TrimSpace(req.Connection.PeerNodeID) == "" || strings.TrimSpace(req.Connection.Username) == "" {
			writeControlError(w, http.StatusBadRequest, errors.New("connection peerNodeId and username are required for HOST_SSH"))
			return
		}
	} else if strings.TrimSpace(req.Connection.Host) == "" || strings.TrimSpace(req.Connection.Username) == "" {
		writeControlError(w, http.StatusBadRequest, errors.New("connection host and username are required"))
		return
	}
	if _, err := sshcore.EffectiveJumpChain(req.Connection); err != nil {
		writeControlError(w, http.StatusBadRequest, err)
		return
	}
	if kind == "sftp" && strings.TrimSpace(req.Connection.PoolLane) == "" {
		req.Connection.PoolLane = sshcore.PoolLaneBulk
	}
	_, planned, err := d.planSSHConnection(r.Context(), req.Connection, streamKind)
	if err != nil {
		status := http.StatusBadRequest
		if errors.Is(err, conn.ErrRouteUnavailable) {
			status = http.StatusBadGateway
		}
		writeControlError(w, status, err)
		return
	}
	promptSID := strings.TrimSpace(req.PromptSessionID)
	if promptSID == "" {
		promptSID = strings.TrimSpace(req.SessionID)
	}

	tok, exp, err := d.NativeSSH().createTicket(&sshSessionTicket{
		Kind:                  kind,
		Connection:            planned,
		Script:                req.Script,
		BasicScript:           req.BasicScript,
		SlowScript:            req.SlowScript,
		DetailInitiallyActive: req.DetailInitiallyActive,
		Cols:                  req.Cols,
		Rows:                  req.Rows,
		Term:                  req.Term,
		PromptSessionID:       promptSID,
		TimeoutSeconds:        req.TimeoutSeconds,
	})
	if err != nil {
		writeControlError(w, http.StatusInternalServerError, err)
		return
	}
	writeControlJSON(w, http.StatusOK, map[string]any{
		"ticket":    tok,
		"expiresAt": exp.UTC().Format(time.RFC3339),
	})
}

func (d *Daemon) handleSSHPromptsPoll(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		writeControlError(w, http.StatusMethodNotAllowed, errors.New("method not allowed"))
		return
	}
	q := r.URL.Query()
	sid := strings.TrimSpace(q.Get("sessionId"))
	timeoutMs := 5000
	if raw := strings.TrimSpace(q.Get("timeoutMs")); raw != "" {
		if v, err := strconv.Atoi(raw); err == nil && v >= 0 {
			timeoutMs = v
		}
	}
	if timeoutMs > 30000 {
		timeoutMs = 30000
	}
	items := d.NativeSSH().poller.Poll(r.Context(), sid, time.Duration(timeoutMs)*time.Millisecond)
	writeControlJSON(w, http.StatusOK, map[string]any{
		"prompts": items,
	})
}

func (d *Daemon) handleSSHPromptsRespond(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeControlError(w, http.StatusMethodNotAllowed, errors.New("method not allowed"))
		return
	}
	var resp sshcore.PromptResponse
	if err := decodeControlBody(r, &resp); err != nil {
		writeControlError(w, http.StatusBadRequest, err)
		return
	}
	if strings.TrimSpace(resp.PromptID) == "" {
		writeControlError(w, http.StatusBadRequest, errors.New("promptId is required"))
		return
	}
	err := d.NativeSSH().prompts.Respond(resp.PromptID, resp)
	writeControlJSON(w, http.StatusOK, map[string]any{
		"ok": err == nil,
	})
}
