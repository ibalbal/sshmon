package netd

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"net/http"
	"strconv"
	"strings"
	"sync"
	"time"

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
// interactive prompt broker, and single-use session ticket store.
type NativeSSHManager struct {
	pool     *sshcore.Pool
	forwards *sshcore.ForwardManager
	prompts  *sshcore.PromptBroker

	directDialOverride func(ctx context.Context, addr string) (net.Conn, error)

	ticketMu sync.Mutex
	tickets  map[string]*sshSessionTicket
}

// NewNativeSSHManager initializes a standalone NativeSSHManager.
func NewNativeSSHManager() *NativeSSHManager {
	pool := sshcore.NewPool()
	return &NativeSSHManager{
		pool:     pool,
		forwards: sshcore.NewForwardManager(pool),
		prompts:  sshcore.NewPromptBroker(),
		tickets:  make(map[string]*sshSessionTicket),
	}
}

// Close shuts down all active tunnels, pooled SSH connections, and pending tickets.
func (m *NativeSSHManager) Close() {
	if m == nil {
		return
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

// SetDirectDialForTest overrides outbound direct TCP dialing for in-process unit tests.
func (m *NativeSSHManager) SetDirectDialForTest(fn func(ctx context.Context, addr string) (net.Conn, error)) {
	m.directDialOverride = fn
}

// NativeSSH returns the daemon's NativeSSHManager (initializes lazily if nil).
func (d *Daemon) NativeSSH() *NativeSSHManager {
	if d.sshManager == nil {
		d.sshManager = NewNativeSSHManager()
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

func (d *Daemon) sshDialOptions(promptSessionID string) sshcore.DialOptions {
	mgr := d.NativeSSH()
	opts := sshcore.DialOptions{
		DirectDial:      mgr.directDialOverride,
		BypassTUNDial:   DialDirectBypassTUN,
		MeshSubnetDial:  d.DialPeerSubnetTCP,
		MeshHostSSHDial: d.DialPeerHostSSH,
	}
	if mgr.directDialOverride != nil {
		// In unit tests with an injected direct dialer, keep bypassTUN routed through test dialer too.
		opts.BypassTUNDial = mgr.directDialOverride
	}
	sid := strings.TrimSpace(promptSessionID)
	if sid != "" {
		opts.Broker = mgr.prompts
		opts.PromptSessionID = sid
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

	report := sshcore.TestConnection(r.Context(), connReq, d.sshDialOptions(sid))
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

	res, err := sshcore.DeployPublicKeyWithPool(r.Context(), d.NativeSSH().pool, req.Connection, pubLine, d.sshDialOptions(sid))
	if err != nil {
		writeControlJSON(w, http.StatusOK, res)
		return
	}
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

	statuses, err := d.NativeSSH().forwards.SyncForwards(r.Context(), sid, req.Connection, req.Rules, d.sshDialOptions(promptSID))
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
	switch kind {
	case "pty", "sftp", "monitor", "exec":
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
	promptSID := strings.TrimSpace(req.PromptSessionID)
	if promptSID == "" {
		promptSID = strings.TrimSpace(req.SessionID)
	}

	tok, exp, err := d.NativeSSH().createTicket(&sshSessionTicket{
		Kind:                  kind,
		Connection:            req.Connection,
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
	items := d.NativeSSH().prompts.Poll(r.Context(), sid, time.Duration(timeoutMs)*time.Millisecond)
	if items == nil {
		items = []sshcore.PromptItem{}
	}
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
	ok := d.NativeSSH().prompts.Respond(resp)
	writeControlJSON(w, http.StatusOK, map[string]any{
		"ok": ok,
	})
}
