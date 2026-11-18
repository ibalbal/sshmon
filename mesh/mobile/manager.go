package mobile

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"sync"
	"sync/atomic"
	"time"

	"github.com/google/uuid"
)

type PromptEvent struct {
	ID    string       `json:"id"`
	Check HostKeyCheck `json:"check"`
}

type pendingPrompt struct {
	id    string
	check HostKeyCheck
	reply chan bool
}

// CollectorStartRequest configures either an SSH collector (direct/jump/mesh_subnet) or a Mesh PEER_METRICS stream.
type CollectorStartRequest struct {
	Transport  TransportMode    `json:"transport"`
	SSH        SSHConnectConfig `json:"ssh"`
	PeerNodeID string           `json:"peerNodeId,omitempty"`
	Basic      string           `json:"basicScript,omitempty"`
	Slow       string           `json:"slowScript,omitempty"`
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
}

// TerminalOpenRequest configures an interactive PTY shell across any of the 4 channels.
type TerminalOpenRequest struct {
	Transport  TransportMode    `json:"transport"`
	SSH        SSHConnectConfig `json:"ssh"`
	PeerNodeID string           `json:"peerNodeId,omitempty"`
	Cols       int              `json:"cols"`
	Rows       int              `json:"rows"`
	Term       string           `json:"term,omitempty"`
}

type TerminalMetaEvent struct {
	State    string       `json:"state"` // "connected", "prompt", "exited", "error"
	Prompt   *PromptEvent `json:"prompt,omitempty"`
	ExitCode int          `json:"exitCode,omitempty"`
	Error    string       `json:"error,omitempty"`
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
	mu       sync.Mutex
	stateDir string
	engine   *MeshMobileEngine

	nextID     atomic.Int64
	collectors sync.Map // int64 -> *collectorSession
	terminals  sync.Map // int64 -> *terminalHandle
	prompts    sync.Map // string -> *pendingPrompt
}

var GlobalBridge = &BridgeManager{}

func (m *BridgeManager) Init(stateDir string) error {
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.engine != nil && m.stateDir == stateDir {
		return nil
	}
	eng, err := NewMeshMobileEngine(stateDir)
	if err != nil {
		return err
	}
	if m.engine != nil {
		_ = m.engine.Close()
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

type meshCallEnvelope struct {
	Action      string             `json:"action"`
	ServerURL   string             `json:"serverUrl,omitempty"`
	Username    string             `json:"username,omitempty"`
	Password    string             `json:"password,omitempty"`
	DeviceName  string             `json:"deviceName,omitempty"`
	Bundle      *AuthSessionBundle `json:"bundle,omitempty"`
	PeerID      string             `json:"peerId,omitempty"`
	Code        string             `json:"code,omitempty"`
	ScopeKey    string             `json:"scopeKey,omitempty"`
	Target      string             `json:"target,omitempty"`
	KeyType     string             `json:"keyType,omitempty"`
	Fingerprint string             `json:"fingerprint,omitempty"`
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

func (m *BridgeManager) MeshCall(reqJSON string) string {
	var req meshCallEnvelope
	if err := json.Unmarshal([]byte(reqJSON), &req); err != nil {
		return jsonErrorString(fmt.Errorf("解析请求失败: %w", err))
	}
	eng, err := m.getEngine()
	if err != nil {
		return jsonErrorString(err)
	}

	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()

	switch req.Action {
	case "login":
		b, err := eng.Login(ctx, req.ServerURL, req.Username, req.Password, req.DeviceName)
		if err != nil {
			return jsonErrorString(err)
		}
		return jsonOKString(map[string]any{"bundle": b})

	case "register":
		b, err := eng.Register(ctx, req.ServerURL, req.Username, req.Password, req.DeviceName)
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
		ps, err := eng.PingPeer(ctx, req.PeerID)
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
		return jsonOKString(map[string]any{"hostKeys": eng.TrustStore().List()})

	case "resetHostKey":
		if err := eng.TrustStore().Reset(req.ScopeKey); err != nil {
			return jsonErrorString(err)
		}
		return jsonOKString(nil)

	case "trustHostKey":
		if err := eng.TrustStore().Trust(req.ScopeKey, req.Target, req.KeyType, req.Fingerprint); err != nil {
			return jsonErrorString(err)
		}
		return jsonOKString(nil)

	default:
		return jsonErrorString(fmt.Errorf("未知操作 %q", req.Action))
	}
}

func (m *BridgeManager) waitPrompt(ctx context.Context, check HostKeyCheck, notify func(PromptEvent), clear func()) (bool, error) {
	pid := uuid.NewString()
	pp := &pendingPrompt{
		id:    pid,
		check: check,
		reply: make(chan bool, 1),
	}
	m.prompts.Store(pid, pp)
	defer func() {
		m.prompts.Delete(pid)
		if clear != nil {
			clear()
		}
	}()

	notify(PromptEvent{ID: pid, Check: check})

	timer := time.NewTimer(2 * time.Minute)
	defer timer.Stop()

	select {
	case <-ctx.Done():
		return false, ctx.Err()
	case <-timer.C:
		return false, errors.New("主机指纹确认已超时")
	case approved := <-pp.reply:
		return approved, nil
	}
}

func (m *BridgeManager) RespondPrompt(promptID string, approved bool) bool {
	val, ok := m.prompts.Load(promptID)
	if !ok {
		return false
	}
	pp := val.(*pendingPrompt)
	select {
	case pp.reply <- approved:
		return true
	default:
		return false
	}
}

// ============================================================================
// Collector Streaming (SM2)
// ============================================================================

func (m *BridgeManager) StartCollector(reqJSON string) int64 {
	id := m.nextID.Add(1)
	ctx, cancel := context.WithCancel(context.Background())
	cs := &collectorSession{
		ctx:    ctx,
		cancel: cancel,
		state:  "connecting",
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

	go m.runCollector(cs, req)
	return id
}

func (m *BridgeManager) runCollector(cs *collectorSession, req CollectorStartRequest) {
	eng, err := m.getEngine()
	if err != nil {
		cs.setError(err)
		return
	}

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

	if req.Transport == TransportMeshPeer {
		err = eng.StreamPeerMetrics(cs.ctx, req.PeerNodeID, onLine)
		if err != nil && cs.ctx.Err() == nil {
			cs.setError(err)
			return
		}
		cs.setStopped()
		return
	}

	sshCfg := req.SSH
	if sshCfg.Transport == "" {
		sshCfg.Transport = req.Transport
	}
	if sshCfg.PeerNodeID == "" && req.PeerNodeID != "" {
		sshCfg.PeerNodeID = req.PeerNodeID
	}

	promptFn := func(check HostKeyCheck) (bool, error) {
		return m.waitPrompt(cs.ctx, check, func(ev PromptEvent) {
			cs.mu.Lock()
			cs.prompt = &ev
			cs.promptDelivered = false
			cs.state = "prompt"
			cs.cond.Broadcast()
			cs.mu.Unlock()
		}, func() {
			cs.mu.Lock()
			cs.prompt = nil
			cs.promptDelivered = false
			if cs.state == "prompt" {
				cs.state = "connecting"
			}
			cs.cond.Broadcast()
			cs.mu.Unlock()
		})
	}

	sshSes, err := ConnectSSH(cs.ctx, sshCfg, eng.TrustStore(), promptFn, eng.DialSubnetTCP)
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
	cs.cond.Broadcast()
	cs.mu.Unlock()

	defer sshSes.Close()

	err = sshSes.StreamCollector(cs.ctx, req.Basic, req.Slow, onLine)
	if err != nil && cs.ctx.Err() == nil {
		cs.setError(err)
		return
	}
	cs.setStopped()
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
			cs.cond.Broadcast()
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
	eng, err := m.getEngine()
	if err != nil {
		th.pushMeta(TerminalMetaEvent{State: "error", Error: err.Error()})
		return
	}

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

	if req.Transport == TransportMeshPeer {
		ts, err = eng.OpenPeerPTY(th.ctx, req.PeerNodeID, cols, rows, req.Term)
		if err != nil {
			if th.ctx.Err() == nil {
				th.pushMeta(TerminalMetaEvent{State: "error", Error: err.Error()})
			}
			return
		}
	} else {
		sshCfg := req.SSH
		if sshCfg.Transport == "" {
			sshCfg.Transport = req.Transport
		}
		if sshCfg.PeerNodeID == "" && req.PeerNodeID != "" {
			sshCfg.PeerNodeID = req.PeerNodeID
		}

		promptFn := func(check HostKeyCheck) (bool, error) {
			return m.waitPrompt(th.ctx, check, func(ev PromptEvent) {
				th.pushMeta(TerminalMetaEvent{State: "prompt", Prompt: &ev})
			}, nil)
		}

		sshSes, err = ConnectSSH(th.ctx, sshCfg, eng.TrustStore(), promptFn, eng.DialSubnetTCP)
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
	th.metaQueue = append(th.metaQueue, TerminalMetaEvent{State: "connected"})
	th.cond.Broadcast()
	th.mu.Unlock()

	if latestCols > 0 && latestRows > 0 && (latestCols != cols || latestRows != rows) {
		_ = ts.Resize(latestCols, latestRows)
	}
}

// ReadTerminal returns:
//   kind = 0: timeout (no bytes or metadata yet)
//   kind = 1: raw PTY output bytes
//   kind = 2: JSON metadata event (connected, prompt, exited, error)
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
			th.cond.Broadcast()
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
			State:    "exited",
			ExitCode: exitCode,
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
