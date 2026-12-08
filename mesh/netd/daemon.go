package netd

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"crypto/subtle"
	"crypto/tls"
	"crypto/x509"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"net/netip"
	"net/url"
	"os"
	"runtime"
	"sort"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"sshmon/mesh/conn"
	"sshmon/mesh/conn/bypass"

	"github.com/gorilla/websocket"
	"github.com/quic-go/quic-go"

	"sshmon/mesh/proto"
)

type Config struct {
	StateDir                 string
	ControlSocket            string
	UDPPort                  int
	STUNAddr1                string        // Optional override; defaults to <serverHost>:3478
	STUNAddr2                string        // Optional override; defaults to <serverHost>:3479
	MetricsInterval          time.Duration // Defaults to 1s (QUIC PEER_METRICS stream)
	SignalMetricsInterval    time.Duration // Defaults to 15s (/ws/signal scalar piggyback)
	SandboxInProcess         bool          // App Sandbox in-process bridge mode: zero child-process helpers & AllowHostPTY disabled by default
	MachineID                string        // Optional raw hardware/device machine ID override (hashed with domain separation before use)
	DisableHardwareMachineID bool          // Disable OS hardware ID and device_machine_id file lookup
	LANMulticastPort         int           // Optional LAN discovery multicast port override (0 = default 41829, <0 = disable)
}

type peerConnEntry struct {
	conn          quic.Connection
	linkType      proto.LinkType
	remoteAddr    string
	remoteUDP     *net.UDPAddr // canonical direct UDP target (nil for LinkRelay)
	pathTier      int          // 0 = LAN/local, 1 = global IPv6, 2 = WAN IPv4, 3 = relay/unknown
	usesAux       bool         // true when backed by a Birthday aux socket
	onClose       func()       // optional cleanup hook executed once conn finishes draining/closing
	activeStreams atomic.Int32
	draining      atomic.Bool
	closeOnce     sync.Once
}

func (e *peerConnEntry) canUpgradeToBetterDirect() bool {
	if e == nil {
		return false
	}
	return e.linkType == proto.LinkRelay || e.pathTier > 0 || e.usesAux
}

func (e *peerConnEntry) acquire() bool {
	if e == nil || e.draining.Load() || e.conn.Context().Err() != nil {
		return false
	}
	e.activeStreams.Add(1)
	if e.draining.Load() || e.conn.Context().Err() != nil {
		if e.activeStreams.Add(-1) <= 0 && e.draining.Load() {
			e.closeGracefully()
		}
		return false
	}
	return true
}

func (e *peerConnEntry) release() {
	if e == nil {
		return
	}
	rem := e.activeStreams.Add(-1)
	if rem <= 0 && e.draining.Load() {
		e.closeGracefully()
	}
}

func (e *peerConnEntry) startDrain() {
	if e == nil {
		return
	}
	e.draining.Store(true)
	if e.activeStreams.Load() <= 0 {
		e.closeGracefully()
	}
}

func (e *peerConnEntry) closeGracefully() {
	e.closeOnce.Do(func() {
		_ = e.conn.CloseWithError(0, "connection closed")
		if e.onClose != nil {
			e.onClose()
		}
	})
}

type trackedStream struct {
	*BufferedStream
	resumable *ResumableClientStream
	entry     *peerConnEntry
	relOnce   sync.Once
}

// LinkType returns the exact transport LinkType of the QUIC connection carrying this stream.
func (ts *trackedStream) LinkType() proto.LinkType {
	if ts == nil {
		return proto.LinkDisconnected
	}
	if ts.resumable != nil {
		return ts.resumable.LinkType()
	}
	if ts.entry == nil {
		return proto.LinkDisconnected
	}
	return ts.entry.linkType
}

// RemoteAddr returns the remote endpoint address of the QUIC connection carrying this stream.
func (ts *trackedStream) RemoteAddr() string {
	if ts == nil {
		return ""
	}
	if ts.resumable != nil {
		return ts.resumable.RemoteAddr()
	}
	if ts.entry == nil {
		return ""
	}
	return ts.entry.remoteAddr
}

func (ts *trackedStream) Read(p []byte) (int, error) {
	if ts.resumable != nil {
		return ts.resumable.Read(p)
	}
	return ts.BufferedStream.Read(p)
}

func (ts *trackedStream) Write(p []byte) (int, error) {
	if ts.resumable != nil {
		return ts.resumable.Write(p)
	}
	return ts.BufferedStream.Write(p)
}

func (ts *trackedStream) SetDeadline(t time.Time) error {
	if ts.resumable != nil {
		return ts.resumable.SetDeadline(t)
	}
	return ts.BufferedStream.SetDeadline(t)
}

func (ts *trackedStream) SetReadDeadline(t time.Time) error {
	if ts.resumable != nil {
		return ts.resumable.SetReadDeadline(t)
	}
	return ts.BufferedStream.SetReadDeadline(t)
}

func (ts *trackedStream) SetWriteDeadline(t time.Time) error {
	if ts.resumable != nil {
		return ts.resumable.SetWriteDeadline(t)
	}
	return ts.BufferedStream.SetWriteDeadline(t)
}

func (ts *trackedStream) CloseWrite() error {
	if ts.resumable != nil {
		return ts.resumable.CloseWrite()
	}
	if ts.BufferedStream != nil {
		return ts.BufferedStream.Close()
	}
	return nil
}

func (ts *trackedStream) releaseRef() {
	ts.relOnce.Do(func() {
		if ts.entry != nil {
			ts.entry.release()
		}
	})
}

func (ts *trackedStream) Close() error {
	if ts.resumable != nil {
		return ts.resumable.Close()
	}
	err := ts.BufferedStream.Close()
	ts.releaseRef()
	return err
}

func (ts *trackedStream) CancelRead(code quic.StreamErrorCode) {
	if ts.resumable != nil {
		ts.resumable.CancelRead(code)
		return
	}
	ts.BufferedStream.CancelRead(code)
	ts.releaseRef()
}

func (ts *trackedStream) CancelWrite(code quic.StreamErrorCode) {
	if ts.resumable != nil {
		ts.resumable.CancelWrite(code)
		return
	}
	ts.BufferedStream.CancelWrite(code)
}

type peerRuntimeMeta struct {
	linkType     proto.LinkType
	rttMillis    int64
	rttUpdatedAt time.Time
	remoteAddr   string
	lastError    string
	lastPunch    time.Time
}

type Daemon struct {
	cfg             Config
	metricsInterval time.Duration

	ctx          context.Context
	cancel       context.CancelFunc
	shutdownCh   chan struct{}
	shutdownOnce sync.Once
	closeOnce    sync.Once
	wg           sync.WaitGroup

	stateMu         sync.RWMutex
	identity        *persistedIdentity
	machineID       string
	pubKey          ed25519.PublicKey
	privKey         ed25519.PrivateKey
	tlsCert         tls.Certificate
	session         *persistedSession
	serverPubKey    ed25519.PublicKey
	selfNAT         proto.NATType
	selfEndpoints   []proto.CandidateEndpoint
	selfLANSubnets  []string
	homeRelayID     string
	relayRegions    []proto.RelayRegion
	netPrefs        proto.NetPreferences
	perHostBypass   map[string]proto.BypassOverride
	peers           map[string]proto.NodeInfo
	punchPeers      map[string]proto.NodeInfo // cross-account grantees introduced via server-verified punch_start
	peerMeta        map[string]*peerRuntimeMeta
	peerPubByID     map[string]ed25519.PublicKey           // cached decoded Ed25519 pubkey by nodeID (zero base64 decode on hot path)
	peerIDByPubKey  map[[ed25519.PublicKeySize]byte]string // O(1) reverse lookup by decoded 32-byte Ed25519 pubkey
	knownPeerKeys   map[string]string                      // TOFU pinned nodeId -> canonical base64 Ed25519 pubkey
	peerLatestKeys  map[string]string                      // latest server-advertised pubkey when keyConflict=true
	peerKeyConflict map[string]bool
	myShares        []proto.ShareCodeInfo
	receivedGrants  []proto.ShareGrantInfo

	magicsock       *MagicSock
	lanDiscoverer   *lanDiscoverer
	portMapper      *PortMapper
	tlsSessionCache tls.ClientSessionCache
	quicTransport   *quic.Transport
	quicListener    *quic.Listener

	connMu            sync.Mutex
	activeConns       map[string]*peerConnEntry
	dialLocks         map[string]*sync.Mutex
	upgradingPeers    map[string]*directUpgradeFlight
	directUpgradeSubs map[string][]chan struct{}

	aclMu            sync.Mutex
	revocationSaveMu sync.Mutex // lock order: revocationSaveMu -> aclMu (released before disk I/O)
	nextStreamSeq    uint64
	revokedGrants    map[string]persistedRevocationEntry
	revokedShares    map[string]persistedRevocationEntry
	grantStreams     map[uint64]*activeGrantStream
	hostPTYStreams   map[uint64]context.CancelFunc
	hostSSHStreams   map[uint64]context.CancelFunc
	localPortStreams map[uint64]activeLocalPortStream
	ptyManager       *ptySessionManager
	resumableManager *resumableSessionManager
	forwardManager   *MeshForwardManager
	sshManagerMu     sync.Mutex
	sshManager       *NativeSSHManager

	ticketRefreshMu     sync.Mutex // leaf lock (never held across network I/O or other Daemon locks)
	ticketRefreshFlight *ticketRefreshCall
	ticketRefreshNextAt map[string]time.Time

	sigMu               sync.Mutex
	sigWriteMu          sync.Mutex
	sigConn             *websocket.Conn
	sigLoopCancel       context.CancelFunc
	signalConnected     atomic.Bool
	hibernated          atomic.Bool
	needsServerResync   atomic.Bool
	networkChangeGen    atomic.Uint64
	signalMetricsNs     atomic.Int64
	signalMetricsWakeCh chan struct{}

	httpTransport       *http.Transport
	httpClient          *http.Client
	wsDialer            *websocket.Dialer
	controlLn           net.Listener
	controlSrv          *http.Server
	controlToken        string
	controlRequireToken bool

	agentMu     sync.Mutex
	agentRT     *agentBrokerRuntime
	agentClosed bool

	workspaceMu sync.Mutex
	workspaceRT *workspaceControlRuntime

	orchestrationMu sync.Mutex
	orchestrationRT *orchestrationControlRuntime
}

func NewDaemon(cfg Config) (*Daemon, error) {
	cfg.StateDir = ExpandPath(cfg.StateDir)
	cfg.ControlSocket = ExpandPath(cfg.ControlSocket)
	if cfg.StateDir == "" {
		return nil, errors.New("--state-dir is required")
	}
	if err := EnsureSecureDir(cfg.StateDir); err != nil {
		return nil, err
	}
	if cfg.MetricsInterval <= 0 {
		cfg.MetricsInterval = time.Second
	}
	if cfg.SignalMetricsInterval <= 0 {
		cfg.SignalMetricsInterval = 15 * time.Second
	}

	machineID := resolveMachineID(cfg)
	id, pub, priv, err := loadOrCreateIdentityWithMachineID(cfg.StateDir, machineID)
	if err != nil {
		return nil, err
	}
	if runtime.GOOS == "ios" {
		if cfg.SandboxInProcess {
			bypass.SetInProcessSandboxMode(true)
		}
		id.SelfPolicy = proto.NodeSelfPolicy{
			AllowHostMetrics: false,
			AllowHostPTY:     false,
			AllowHostSSH:     false,
			HostSSHPort:      proto.DefaultHostSSHPort,
			ActAsConnector:   false,
			SubnetPolicy:     proto.SubnetPolicy{Mode: proto.SubnetNone},
		}
	} else if cfg.SandboxInProcess {
		bypass.SetInProcessSandboxMode(true)
		// App Sandbox in-process mode strictly disables direct host PTY/SFTP and read-only triage agent while preserving AllowHostSSH.
		id.SelfPolicy.AllowHostPTY = false
		id.SelfPolicy.AllowReadOnlyTriageAgent = false
	}
	id.SelfPolicy.HostSSHPort = proto.NormalizeHostSSHPort(id.SelfPolicy.HostSSHPort)
	if id.SelfPolicy.AllowHostSSH {
		if clean := proto.SanitizeHostSSHUser(id.SelfPolicy.HostSSHUser); clean != "" {
			id.SelfPolicy.HostSSHUser = clean
		} else {
			id.SelfPolicy.HostSSHUser = localSSHUsername()
		}
	} else {
		id.SelfPolicy.HostSSHUser = ""
	}
	sess, err := loadSession(cfg.StateDir)
	if err != nil {
		return nil, err
	}
	tlsCert, err := BuildNodeTLSCertificate(priv, id.NodeID)
	if err != nil {
		return nil, err
	}

	ctx, cancel := context.WithCancel(context.Background())
	netPrefs := loadNetPreferences(cfg.StateDir)
	perHostBypass := loadPerHostBypass(cfg.StateDir)
	revokedGrants, revokedShares := loadRevocations(cfg.StateDir, time.Now())
	d := &Daemon{
		cfg:                 cfg,
		metricsInterval:     cfg.MetricsInterval,
		ctx:                 ctx,
		cancel:              cancel,
		shutdownCh:          make(chan struct{}),
		identity:            id,
		machineID:           machineID,
		pubKey:              pub,
		privKey:             priv,
		tlsCert:             tlsCert,
		session:             sess,
		selfNAT:             proto.NATUnknown,
		netPrefs:            netPrefs,
		perHostBypass:       perHostBypass,
		peers:               make(map[string]proto.NodeInfo),
		punchPeers:          make(map[string]proto.NodeInfo),
		peerMeta:            make(map[string]*peerRuntimeMeta),
		peerPubByID:         make(map[string]ed25519.PublicKey),
		peerIDByPubKey:      make(map[[ed25519.PublicKeySize]byte]string),
		knownPeerKeys:       loadKnownPeerKeys(cfg.StateDir),
		peerLatestKeys:      make(map[string]string),
		peerKeyConflict:     make(map[string]bool),
		myShares:            []proto.ShareCodeInfo{},
		receivedGrants:      []proto.ShareGrantInfo{},
		tlsSessionCache:     tls.NewLRUClientSessionCache(64),
		activeConns:         make(map[string]*peerConnEntry),
		dialLocks:           make(map[string]*sync.Mutex),
		upgradingPeers:      make(map[string]*directUpgradeFlight),
		directUpgradeSubs:   make(map[string][]chan struct{}),
		revokedGrants:       revokedGrants,
		revokedShares:       revokedShares,
		grantStreams:        make(map[uint64]*activeGrantStream),
		hostPTYStreams:      make(map[uint64]context.CancelFunc),
		hostSSHStreams:      make(map[uint64]context.CancelFunc),
		localPortStreams:    make(map[uint64]activeLocalPortStream),
		ptyManager:          newPTYSessionManager(),
		resumableManager:    newResumableSessionManager(),
		signalMetricsWakeCh: make(chan struct{}, 1),
	}
	d.forwardManager = newMeshForwardManager(d)
	d.httpTransport = &http.Transport{
		DialContext:         d.dialServerContext,
		ForceAttemptHTTP2:   true,
		MaxIdleConns:        16,
		IdleConnTimeout:     60 * time.Second,
		TLSHandshakeTimeout: 8 * time.Second,
	}
	d.httpClient = &http.Client{
		Timeout:   12 * time.Second,
		Transport: d.httpTransport,
	}
	d.wsDialer = &websocket.Dialer{
		HandshakeTimeout: 8 * time.Second,
		NetDialContext:   d.dialServerContext,
	}
	d.signalMetricsNs.Store(int64(cfg.SignalMetricsInterval))

	if sess.ServerPublicKey != "" {
		if spk, err := DecodeEd25519PublicKey(sess.ServerPublicKey); err == nil {
			d.serverPubKey = spk
		}
	}

	ms, err := NewMagicSock(cfg.UDPPort, id.NodeID, pub, priv, d.lookupPeerPublicKey, d.onDirectReady)
	if err != nil {
		cancel()
		return nil, err
	}
	ms.SetRelayAuthProvider(d.provideRelayAuth)
	ms.SetHomeRelayCallback(d.onHomeRelayChanged)
	ms.SetBypassTUN(netPrefs.BypassTUN && sess.ServerURL != "" && !isLoopbackServerURL(sess.ServerURL))
	d.magicsock = ms
	d.portMapper = NewPortMapper(ms.UDPPort(), netPrefs.EnablePortMap)

	// Discover initial local interface candidates and LAN subnets immediately (with accurate dual IPv4/IPv6 ports)
	cands, subnets, hasIPv6 := DiscoverLocalInterfacesDualPort(ms.UDPPort(), ms.UDP6Port())
	d.selfEndpoints = cands
	d.selfLANSubnets = subnets
	if hasIPv6 {
		d.selfNAT = proto.NATPublicOrIPv6
	}

	d.quicTransport = &quic.Transport{
		Conn:               ms,
		ConnectionIDLength: 8,
	}

	serverTLS := BuildServerTLSConfig(tlsCert, d.verifyInboundHandshakeCaller)
	ln, err := d.quicTransport.Listen(serverTLS, serverQUICConfig())
	if err != nil {
		_ = ms.Close()
		cancel()
		return nil, fmt.Errorf("listen quic: %w", err)
	}
	d.quicListener = ln

	if err := d.initAgentBroker(); err != nil {
		_ = ln.Close()
		_ = ms.Close()
		cancel()
		return nil, fmt.Errorf("init agent broker: %w", err)
	}

	d.sshManager = newDaemonNativeSSHManager(d)
	return d, nil
}

func defaultQUICConfig() *quic.Config {
	return directQUICConfig()
}

func serverQUICConfig() *quic.Config {
	cfg := directQUICConfig()
	cfg.GetConfigForClient = func(info *quic.ClientHelloInfo) (*quic.Config, error) {
		if info != nil && isRelayAddr(info.RemoteAddr) {
			return relayQUICConfig(), nil
		}
		return directQUICConfig(), nil
	}
	return cfg
}

func directQUICConfig() *quic.Config {
	return &quic.Config{
		HandshakeIdleTimeout:           6 * time.Second,
		MaxIdleTimeout:                 180 * time.Second,
		KeepAlivePeriod:                15 * time.Second,
		InitialStreamReceiveWindow:     4 * 1024 * 1024,
		MaxStreamReceiveWindow:         32 * 1024 * 1024,
		InitialConnectionReceiveWindow: 8 * 1024 * 1024,
		MaxConnectionReceiveWindow:     64 * 1024 * 1024,
		MaxIncomingStreams:             256,
		MaxIncomingUniStreams:          64,
		InitialPacketSize:              1200,
		// MagicSock implements OOBCapablePacketConn + DF socket options, allowing DPLPMTUD
		// to safely probe from 1200B up to 1452B on Direct UDP paths.
		DisablePathMTUDiscovery: false,
	}
}

func relayQUICConfig() *quic.Config {
	return &quic.Config{
		HandshakeIdleTimeout:           6 * time.Second,
		MaxIdleTimeout:                 180 * time.Second,
		KeepAlivePeriod:                15 * time.Second,
		InitialStreamReceiveWindow:     2 * 1024 * 1024,
		MaxStreamReceiveWindow:         16 * 1024 * 1024,
		InitialConnectionReceiveWindow: 4 * 1024 * 1024,
		MaxConnectionReceiveWindow:     32 * 1024 * 1024,
		MaxIncomingStreams:             256,
		MaxIncomingUniStreams:          64,
		InitialPacketSize:              1200,
		DisablePathMTUDiscovery:        true,
	}
}

func (d *Daemon) Start() error {
	if d.lanDiscoverer == nil {
		d.lanDiscoverer = startLANDiscoverer(d, d.cfg.LANMulticastPort)
	}

	d.wg.Add(1)
	go func() {
		defer d.wg.Done()
		d.acceptQUICLoop()
	}()

	d.wg.Add(1)
	go func() {
		defer d.wg.Done()
		d.runRelayRecoveryLoop()
	}()

	d.wg.Add(1)
	go func() {
		defer d.wg.Done()
		d.runNATKeepaliveLoop()
	}()

	if d.cfg.ControlSocket != "" {
		if err := d.startControlServer(d.cfg.ControlSocket); err != nil {
			return err
		}
		if d.agentHookAllowed() {
			if _, err := d.EnsureAgentHookListener(); err != nil {
				log.Printf("[netd] agent broker loopback hook listener unavailable: %v", err)
			}
		}
	}

	// If session was persisted from previous run, resume server sync & signaling in background
	d.stateMu.RLock()
	loggedIn := d.session.LoggedIn && d.session.ServerURL != "" && d.session.AccessToken != ""
	d.stateMu.RUnlock()
	if loggedIn {
		go func() {
			if err := d.syncWithServer(d.ctx); err != nil {
				d.needsServerResync.Store(true)
			}
			d.ensureSignalLoop()
		}()
	} else if d.cfg.STUNAddr1 != "" || d.cfg.STUNAddr2 != "" {
		go d.refreshNATProbe(d.ctx, "")
	}

	return nil
}

func (d *Daemon) Close() error {
	d.closeOnce.Do(func() {
		d.RequestShutdown()
		d.cancel()
		d.stopSignalLoop()

		if d.lanDiscoverer != nil {
			d.lanDiscoverer.Close()
		}
		if d.forwardManager != nil {
			d.forwardManager.CloseAll()
		}
		if d.portMapper != nil {
			d.portMapper.Close()
		}

		d.closeAgentBroker()

		if d.controlSrv != nil {
			ctx, c := context.WithTimeout(context.Background(), 2*time.Second)
			_ = d.controlSrv.Shutdown(ctx)
			c()
		}
		if d.controlLn != nil {
			_ = d.controlLn.Close()
		}
		cleanupControlSocket(d.cfg.ControlSocket)

		d.connMu.Lock()
		closingConns := d.activeConns
		d.activeConns = make(map[string]*peerConnEntry)
		d.connMu.Unlock()
		for _, entry := range closingConns {
			entry.closeGracefully()
		}

		if d.ptyManager != nil {
			d.ptyManager.CloseAll()
		}
		if d.resumableManager != nil {
			d.resumableManager.CloseAll()
		}
		d.terminateAllHostPTYStreams()
		d.terminateAllHostSSHStreams()
		d.terminateLocalPortStreams(true, nil)
		if mgr := d.existingNativeSSH(); mgr != nil {
			mgr.Close()
		}

		if d.quicListener != nil {
			_ = d.quicListener.Close()
		}
		if d.quicTransport != nil {
			_ = d.quicTransport.Close()
		}
		if d.magicsock != nil {
			_ = d.magicsock.Close()
		}
		d.wg.Wait()
	})
	return nil
}

// ShutdownCh returns a channel closed when graceful shutdown is requested (via /v1/shutdown, Close, or parent watchdog).
func (d *Daemon) ShutdownCh() <-chan struct{} {
	return d.shutdownCh
}

// RequestShutdown triggers graceful daemon shutdown on all platforms (including Windows where SIGTERM signaling is unavailable).
func (d *Daemon) RequestShutdown() {
	d.shutdownOnce.Do(func() {
		close(d.shutdownCh)
	})
}

// ControlAddr returns the actual bound control listener address (useful when bound to tcp://127.0.0.1:0).
func (d *Daemon) ControlAddr() string {
	if d.controlLn == nil {
		return ""
	}
	return d.controlLn.Addr().String()
}

// ControlToken returns the local control API authentication token persisted in <stateDir>/control.token.
func (d *Daemon) ControlToken() string {
	return d.controlToken
}

// ============================================================================
// Identity, Directory, Policy & Revocation State Accessors
// ============================================================================

const errSelfPeerTunnel = "无法通过组网隧道连接本机自身，请从其他设备连接本机"

func (d *Daemon) SelfNodeID() string {
	d.stateMu.RLock()
	defer d.stateMu.RUnlock()
	return d.identity.NodeID
}

// SelfMachineID returns the privacy-preserving hashed hardware/device machine ID (empty when unavailable or disabled in tests).
func (d *Daemon) SelfMachineID() string {
	d.stateMu.RLock()
	defer d.stateMu.RUnlock()
	return d.machineID
}

func (d *Daemon) SelfPublicKey() ed25519.PublicKey {
	out := make([]byte, len(d.pubKey))
	copy(out, d.pubKey)
	return ed25519.PublicKey(out)
}

func (d *Daemon) SelfPublicKeyBase64() string {
	d.stateMu.RLock()
	defer d.stateMu.RUnlock()
	return d.identity.PublicKey
}

func (d *Daemon) UDPPort() int {
	return d.magicsock.UDPPort()
}

func (d *Daemon) MagicSock() *MagicSock {
	return d.magicsock
}

func (d *Daemon) GetSelfPolicy() proto.NodeSelfPolicy {
	d.stateMu.RLock()
	defer d.stateMu.RUnlock()
	return cloneSelfPolicy(d.identity.SelfPolicy)
}

func cloneSelfPolicy(p proto.NodeSelfPolicy) proto.NodeSelfPolicy {
	out := p
	if len(p.SubnetPolicy.AllowedRules) > 0 {
		out.SubnetPolicy.AllowedRules = append([]string(nil), p.SubnetPolicy.AllowedRules...)
	}
	if len(p.LocalForwardPorts) > 0 {
		out.LocalForwardPorts = append([]int(nil), p.LocalForwardPorts...)
	}
	return out
}

func (d *Daemon) SetSelfPolicyLocal(policy proto.NodeSelfPolicy) error {
	normPort, err := proto.ValidateHostSSHPort(policy.HostSSHPort)
	if err != nil {
		return err
	}
	policy.HostSSHPort = normPort
	if policy.SubnetPolicy.Mode == "" {
		policy.SubnetPolicy.Mode = proto.SubnetNone
	}
	if runtime.GOOS == "ios" {
		policy.AllowHostMetrics = false
		policy.AllowHostPTY = false
		policy.AllowHostSSH = false
		policy.HostSSHUser = ""
		policy.AllowLocalForwards = false
		policy.LocalForwardPorts = nil
		policy.AllowReadOnlyTriageAgent = false
		policy.ActAsConnector = false
		policy.SubnetPolicy = proto.SubnetPolicy{Mode: proto.SubnetNone}
	} else {
		if d.cfg.SandboxInProcess {
			policy.AllowHostPTY = false
			policy.AllowReadOnlyTriageAgent = false
		}
		if policy.AllowHostSSH {
			if clean := proto.SanitizeHostSSHUser(policy.HostSSHUser); clean != "" {
				policy.HostSSHUser = clean
			} else {
				policy.HostSSHUser = localSSHUsername()
			}
		} else {
			policy.HostSSHUser = ""
		}
		policy.LocalForwardPorts = proto.SanitizeLocalForwardPorts(policy.LocalForwardPorts)
		if !policy.AllowLocalForwards || len(policy.LocalForwardPorts) == 0 {
			policy.AllowLocalForwards = false
		}
	}
	d.stateMu.Lock()
	wasMetrics := d.identity.SelfPolicy.AllowHostMetrics
	wasHostSSH := d.identity.SelfPolicy.AllowHostSSH
	wasLocalFwd := d.identity.SelfPolicy.AllowLocalForwards
	wasConnector := d.identity.SelfPolicy.ActAsConnector
	prevHostSSHPort := d.identity.SelfPolicy.EffectiveHostSSHPort()
	d.identity.SelfPolicy = cloneSelfPolicy(policy)
	idCopy := *d.identity
	d.stateMu.Unlock()
	if wasHostSSH && (!policy.AllowHostSSH || prevHostSSHPort != policy.EffectiveHostSSHPort()) {
		d.terminateAllHostSSHStreams()
		if d.resumableManager != nil {
			d.resumableManager.TerminateByKind(proto.StreamHostSSH)
		}
	}
	if wasLocalFwd && !policy.AllowLocalForwards {
		d.terminateLocalPortStreams(true, nil)
		if d.resumableManager != nil {
			d.resumableManager.TerminateByKind(proto.StreamLocalPort)
		}
	} else if policy.AllowLocalForwards {
		d.terminateLocalPortStreams(false, policy.LocalForwardPorts)
		if d.resumableManager != nil {
			d.resumableManager.TerminateDisallowedLocalPorts(policy.LocalForwardPorts)
		}
	}
	if !policy.AllowHostPTY {
		d.terminateAllHostPTYStreams()
		if d.ptyManager != nil {
			d.ptyManager.CloseAll()
		}
		if d.resumableManager != nil {
			d.resumableManager.TerminateByKind(proto.StreamPeerSFTP)
		}
	}
	if wasConnector && (!policy.ActAsConnector || policy.SubnetPolicy.Mode == proto.SubnetNone) && d.resumableManager != nil {
		d.resumableManager.TerminateByKind(proto.StreamSubnetTCP)
	}
	var saveErr error
	if strings.TrimSpace(d.cfg.StateDir) != "" {
		saveErr = saveIdentity(d.cfg.StateDir, &idCopy)
	}
	if !wasMetrics && policy.AllowHostMetrics {
		d.wakeSignalMetricsLoop()
	}
	return saveErr
}

func (d *Daemon) CurrentSignalMetricsInterval() time.Duration {
	ns := d.signalMetricsNs.Load()
	if ns <= 0 {
		return 15 * time.Second
	}
	return time.Duration(ns)
}

func (d *Daemon) wakeSignalMetricsLoop() {
	select {
	case d.signalMetricsWakeCh <- struct{}{}:
	default:
	}
}

func (d *Daemon) SetHTTPClientForTest(cli *http.Client) {
	if cli != nil {
		d.httpClient = cli
	}
}

func (d *Daemon) SetWebSocketDialerForTest(dialer *websocket.Dialer) {
	if dialer != nil {
		d.wsDialer = dialer
	}
}

func (d *Daemon) GetSelfNATType() proto.NATType {
	d.stateMu.RLock()
	defer d.stateMu.RUnlock()
	return d.selfNAT
}

func (d *Daemon) SetSelfNATForTest(nat proto.NATType, endpoints []proto.CandidateEndpoint, lanSubnets []string) {
	d.stateMu.Lock()
	d.selfNAT = nat
	if endpoints != nil {
		d.selfEndpoints = append([]proto.CandidateEndpoint(nil), endpoints...)
	}
	if lanSubnets != nil {
		d.selfLANSubnets = append([]string(nil), lanSubnets...)
	}
	d.stateMu.Unlock()
}

func (d *Daemon) GetSelfLANSubnets() []string {
	d.stateMu.RLock()
	defer d.stateMu.RUnlock()
	return append([]string(nil), d.selfLANSubnets...)
}

func (d *Daemon) GetServerPublicKey() ed25519.PublicKey {
	d.stateMu.RLock()
	defer d.stateMu.RUnlock()
	if len(d.serverPubKey) != ed25519.PublicKeySize {
		return nil
	}
	out := make([]byte, ed25519.PublicKeySize)
	copy(out, d.serverPubKey)
	return ed25519.PublicKey(out)
}

func (d *Daemon) SetServerPublicKey(pub ed25519.PublicKey) {
	d.stateMu.Lock()
	if len(pub) == ed25519.PublicKeySize {
		cp := make([]byte, ed25519.PublicKeySize)
		copy(cp, pub)
		d.serverPubKey = ed25519.PublicKey(cp)
	} else {
		d.serverPubKey = nil
	}
	d.stateMu.Unlock()
}

func (d *Daemon) SetOwnerUserForTest(user proto.UserInfo) {
	d.stateMu.Lock()
	u := user
	d.session.User = &u
	d.session.LoggedIn = true
	d.stateMu.Unlock()
}

func (d *Daemon) applyTOFUAndStorePeerLocked(peer proto.NodeInfo) (pinnedChanged bool) {
	if peer.PublicKey != "" {
		if pubBytes, err := DecodeEd25519PublicKey(peer.PublicKey); err == nil {
			canon := encodeEd25519Base64(pubBytes)
			if pinned, exists := d.knownPeerKeys[peer.ID]; !exists || pinned == "" {
				d.knownPeerKeys[peer.ID] = canon
				d.peerKeyConflict[peer.ID] = false
				delete(d.peerLatestKeys, peer.ID)
				peer.PublicKey = canon
				pinnedChanged = true
			} else if pinned != canon {
				// TOFU Violation: Server or attacker attempted to swap this peer's Ed25519 public key!
				d.peerKeyConflict[peer.ID] = true
				d.peerLatestKeys[peer.ID] = canon
				peer.PublicKey = pinned // Keep pinned key so MITM handshake is strictly blocked!
			} else {
				d.peerKeyConflict[peer.ID] = false
				delete(d.peerLatestKeys, peer.ID)
				peer.PublicKey = canon
			}
			if peer.KeyFingerprint == "" {
				peer.KeyFingerprint = proto.PublicKeyFingerprint(peer.PublicKey)
			}
		}
	}
	prevPeer, hadPrev := d.peers[peer.ID]
	d.peers[peer.ID] = peer
	d.indexPeerKeyLocked(peer.ID, peer.PublicKey, true)
	if d.magicsock != nil {
		d.magicsock.SetPeerHomeRelay(peer.ID, peer.HomeRelayID)
	}
	meta, ok := d.peerMeta[peer.ID]
	if !ok {
		d.peerMeta[peer.ID] = &peerRuntimeMeta{linkType: proto.LinkDisconnected}
	} else if hasNewCandidateEndpoints(prevPeer.Endpoints, peer.Endpoints, hadPrev) {
		meta.lastPunch = time.Time{}
	}
	return pinnedChanged
}

func (d *Daemon) indexPeerKeyLocked(nodeID, pubKeyB64 string, includeReverse bool) {
	if d.peerPubByID == nil {
		d.peerPubByID = make(map[string]ed25519.PublicKey)
	}
	if d.peerIDByPubKey == nil {
		d.peerIDByPubKey = make(map[[ed25519.PublicKeySize]byte]string)
	}
	if prev, ok := d.peerPubByID[nodeID]; ok && len(prev) == ed25519.PublicKeySize {
		var prevArr [ed25519.PublicKeySize]byte
		copy(prevArr[:], prev)
		if d.peerIDByPubKey[prevArr] == nodeID {
			delete(d.peerIDByPubKey, prevArr)
		}
		delete(d.peerPubByID, nodeID)
	}
	if pubKeyB64 == "" {
		return
	}
	pub, err := DecodeEd25519PublicKey(pubKeyB64)
	if err != nil || len(pub) != ed25519.PublicKeySize {
		return
	}
	d.peerPubByID[nodeID] = pub
	if includeReverse {
		var arr [ed25519.PublicKeySize]byte
		copy(arr[:], pub)
		d.peerIDByPubKey[arr] = nodeID
	}
}

func (d *Daemon) removePeerKeyIndexLocked(nodeID string) {
	if prev, ok := d.peerPubByID[nodeID]; ok && len(prev) == ed25519.PublicKeySize {
		var prevArr [ed25519.PublicKeySize]byte
		copy(prevArr[:], prev)
		if d.peerIDByPubKey[prevArr] == nodeID {
			delete(d.peerIDByPubKey, prevArr)
		}
	}
	delete(d.peerPubByID, nodeID)
}

func hasNewCandidateEndpoints(oldList, newList []proto.CandidateEndpoint, hadPrev bool) bool {
	if len(newList) == 0 {
		return false
	}
	if !hadPrev || len(oldList) == 0 {
		return true
	}
	known := make(map[string]bool, len(oldList))
	for _, ep := range oldList {
		known[ep.Addr] = true
	}
	for _, ep := range newList {
		if ep.Addr != "" && !known[ep.Addr] {
			return true
		}
	}
	return false
}

func encodeEd25519Base64(pub ed25519.PublicKey) string {
	const std = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
	// Standard 32-byte -> 44-char base64 helper via proto fingerprint/std encoding
	var b bytes.Buffer
	enc := json.NewEncoder(&b)
	_ = enc
	return encodeBase64Std(pub)
}

func (d *Daemon) closePeerConnImmediate(peerID string) {
	var active *peerConnEntry
	var subs []chan struct{}
	d.connMu.Lock()
	if entry, ok := d.activeConns[peerID]; ok {
		active = entry
		delete(d.activeConns, peerID)
	}
	if waiters, ok := d.directUpgradeSubs[peerID]; ok {
		subs = waiters
		delete(d.directUpgradeSubs, peerID)
	}
	d.connMu.Unlock()
	for _, ch := range subs {
		close(ch)
	}
	if active != nil {
		active.closeGracefully()
	}
	if d.magicsock != nil {
		d.magicsock.InvalidatePeerDirect(peerID)
	}
}

func (d *Daemon) hasPeerOrPin(nodeID string) bool {
	nodeID = strings.TrimSpace(nodeID)
	if nodeID == "" {
		return false
	}
	d.stateMu.RLock()
	_, inPeers := d.peers[nodeID]
	_, inPins := d.knownPeerKeys[nodeID]
	d.stateMu.RUnlock()
	return inPeers || inPins
}

// RemovePeerLocal immediately evicts a deleted peer from local directory, TOFU pins, active QUIC connections, and MagicSock cache.
func (d *Daemon) RemovePeerLocal(nodeID string) {
	nodeID = strings.TrimSpace(nodeID)
	if nodeID == "" {
		return
	}
	d.closePeerConnImmediate(nodeID)
	if d.forwardManager != nil {
		d.forwardManager.CloseByPeer(nodeID)
	}

	var pinnedSnap map[string]string
	d.stateMu.Lock()
	delete(d.peers, nodeID)
	delete(d.punchPeers, nodeID)
	delete(d.peerMeta, nodeID)
	delete(d.peerLatestKeys, nodeID)
	delete(d.peerKeyConflict, nodeID)
	d.removePeerKeyIndexLocked(nodeID)
	if _, hadPin := d.knownPeerKeys[nodeID]; hadPin {
		delete(d.knownPeerKeys, nodeID)
		pinnedSnap = copyStringMap(d.knownPeerKeys)
	}
	d.stateMu.Unlock()
	if pinnedSnap != nil {
		_ = saveKnownPeerKeys(d.cfg.StateDir, pinnedSnap)
	}
}

// SyncPeersFromList reconciles the local peer directory against an authoritative list from GET /api/v1/nodes,
// upserting returned peers and pruning peers deleted or retired on the server.
func (d *Daemon) SyncPeersFromList(nodes []proto.NodeInfo) {
	selfID := d.SelfNodeID()
	var removedIDs []string
	var pinnedSnap map[string]string
	var prewarmList []proto.NodeInfo

	d.stateMu.Lock()
	present := make(map[string]bool, len(nodes))
	pinnedChanged := false
	for _, n := range nodes {
		if n.ID == "" || n.ID == selfID {
			continue
		}
		present[n.ID] = true
		if d.applyTOFUAndStorePeerLocked(n) {
			pinnedChanged = true
		}
	}
	for existingID := range d.peers {
		if !present[existingID] {
			delete(d.peers, existingID)
			delete(d.peerMeta, existingID)
			delete(d.peerLatestKeys, existingID)
			delete(d.peerKeyConflict, existingID)
			d.removePeerKeyIndexLocked(existingID)
			removedIDs = append(removedIDs, existingID)
		}
	}
	if pinnedChanged {
		pinnedSnap = copyStringMap(d.knownPeerKeys)
	}
	prewarmList = make([]proto.NodeInfo, 0, len(d.peers))
	for pid, peer := range d.peers {
		if !d.peerKeyConflict[pid] {
			prewarmList = append(prewarmList, peer)
		}
	}
	d.stateMu.Unlock()

	for _, rid := range removedIDs {
		d.closePeerConnImmediate(rid)
	}
	if len(removedIDs) > 0 {
		d.ticketRefreshMu.Lock()
		for _, rid := range removedIDs {
			delete(d.ticketRefreshNextAt, rid)
		}
		d.ticketRefreshMu.Unlock()
	}
	if pinnedChanged {
		_ = saveKnownPeerKeys(d.cfg.StateDir, pinnedSnap)
	}
	d.prewarmPeerDirectPaths(prewarmList)
}

func (d *Daemon) UpsertPeer(peer proto.NodeInfo) {
	if peer.ID == "" || peer.ID == d.SelfNodeID() {
		return
	}
	d.stateMu.Lock()
	changed := d.applyTOFUAndStorePeerLocked(peer)
	stored := d.peers[peer.ID]
	conflict := d.peerKeyConflict[peer.ID]
	var snapshot map[string]string
	if changed {
		snapshot = copyStringMap(d.knownPeerKeys)
	}
	d.stateMu.Unlock()
	if changed {
		_ = saveKnownPeerKeys(d.cfg.StateDir, snapshot)
	}
	if !conflict {
		d.prewarmPeerDirectPaths([]proto.NodeInfo{stored})
	}
}

// TrustPeerKey explicitly accepts and re-pins the latest server-advertised Ed25519 public key for a reinstalled peer.
func (d *Daemon) TrustPeerKey(nodeID string) error {
	nodeID = strings.TrimSpace(nodeID)
	d.stateMu.Lock()
	peer, ok := d.peers[nodeID]
	if !ok {
		d.stateMu.Unlock()
		return fmt.Errorf("unknown peer %q", nodeID)
	}
	latest := d.peerLatestKeys[nodeID]
	if latest != "" {
		d.knownPeerKeys[nodeID] = latest
		peer.PublicKey = latest
		peer.KeyFingerprint = proto.PublicKeyFingerprint(latest)
		d.peers[nodeID] = peer
		d.indexPeerKeyLocked(nodeID, latest, true)
	}
	d.peerKeyConflict[nodeID] = false
	delete(d.peerLatestKeys, nodeID)
	snapshot := copyStringMap(d.knownPeerKeys)
	d.stateMu.Unlock()

	return saveKnownPeerKeys(d.cfg.StateDir, snapshot)
}

func copyStringMap(src map[string]string) map[string]string {
	out := make(map[string]string, len(src))
	for k, v := range src {
		out[k] = v
	}
	return out
}

func (d *Daemon) lookupPeerPublicKey(nodeID string) (ed25519.PublicKey, bool) {
	d.stateMu.RLock()
	p, ok := d.peers[nodeID]
	if !ok {
		p, ok = d.punchPeers[nodeID]
	}
	conflict := d.peerKeyConflict[nodeID]
	cached := d.peerPubByID[nodeID]
	d.stateMu.RUnlock()
	if !ok || p.PublicKey == "" || p.PendingApproval || conflict {
		return nil, false
	}
	if len(cached) == ed25519.PublicKeySize {
		return cached, true
	}
	pub, err := DecodeEd25519PublicKey(p.PublicKey)
	if err != nil {
		return nil, false
	}
	return pub, true
}

func (d *Daemon) findSameAccountPeerByPubKey(callerPub ed25519.PublicKey) (proto.NodeInfo, bool) {
	if len(callerPub) != ed25519.PublicKeySize {
		return proto.NodeInfo{}, false
	}
	var keyArr [ed25519.PublicKeySize]byte
	copy(keyArr[:], callerPub)

	d.stateMu.RLock()
	defer d.stateMu.RUnlock()
	if d.session.User == nil || d.session.User.ID == "" {
		return proto.NodeInfo{}, false
	}
	selfOwner := d.session.User.ID
	if id, ok := d.peerIDByPubKey[keyArr]; ok {
		if p, exists := d.peers[id]; exists && !p.PendingApproval && !d.peerKeyConflict[id] &&
			p.OwnerUserID == selfOwner && !p.IsSharedWithMe {
			if cached := d.peerPubByID[id]; len(cached) == ed25519.PublicKeySize && subtle.ConstantTimeCompare(cached, callerPub) == 1 {
				return p, true
			}
		}
	}
	for id, p := range d.peers {
		if p.OwnerUserID != selfOwner || p.IsSharedWithMe || p.PendingApproval || d.peerKeyConflict[id] {
			continue
		}
		if _, indexed := d.peerPubByID[id]; indexed {
			continue
		}
		pub, err := DecodeEd25519PublicKey(p.PublicKey)
		if err == nil && subtle.ConstantTimeCompare(pub, callerPub) == 1 {
			return p, true
		}
	}
	return proto.NodeInfo{}, false
}

func (d *Daemon) findAnyKnownPeerByPubKey(callerPub ed25519.PublicKey) (proto.NodeInfo, bool) {
	if len(callerPub) != ed25519.PublicKeySize {
		return proto.NodeInfo{}, false
	}
	var keyArr [ed25519.PublicKeySize]byte
	copy(keyArr[:], callerPub)

	d.stateMu.RLock()
	defer d.stateMu.RUnlock()
	if id, ok := d.peerIDByPubKey[keyArr]; ok {
		if p, exists := d.peers[id]; exists && !p.PendingApproval && !d.peerKeyConflict[id] {
			if cached := d.peerPubByID[id]; len(cached) == ed25519.PublicKeySize && subtle.ConstantTimeCompare(cached, callerPub) == 1 {
				return p, true
			}
		}
	}
	for id, p := range d.peers {
		if p.PendingApproval || d.peerKeyConflict[id] {
			continue
		}
		if _, indexed := d.peerPubByID[id]; indexed {
			continue
		}
		pub, err := DecodeEd25519PublicKey(p.PublicKey)
		if err == nil && subtle.ConstantTimeCompare(pub, callerPub) == 1 {
			return p, true
		}
	}
	return proto.NodeInfo{}, false
}

func (d *Daemon) verifyInboundHandshakeCaller(pub ed25519.PublicKey, _ *x509.Certificate) error {
	// If this node has a ServerPublicKey configured, cross-account callers are authenticated via
	// signed GrantTicket on StreamOpenRequest (with caller's Ed25519 pubkey pinned in ticket.AllowedPubKeys).
	// If no ServerPublicKey is configured, only known peers in the local directory can be authorized!
	if len(d.GetServerPublicKey()) == ed25519.PublicKeySize {
		return nil
	}
	if _, ok := d.findAnyKnownPeerByPubKey(pub); ok {
		return nil
	}
	return errors.New("unrecognized peer Ed25519 public key")
}

func (d *Daemon) registerHostPTYStream(cancel context.CancelFunc) uint64 {
	d.aclMu.Lock()
	defer d.aclMu.Unlock()
	d.nextStreamSeq++
	id := d.nextStreamSeq
	if d.hostPTYStreams == nil {
		d.hostPTYStreams = make(map[uint64]context.CancelFunc)
	}
	d.hostPTYStreams[id] = cancel
	return id
}

func (d *Daemon) unregisterHostPTYStream(id uint64) {
	d.aclMu.Lock()
	delete(d.hostPTYStreams, id)
	d.aclMu.Unlock()
}

func (d *Daemon) terminateAllHostPTYStreams() {
	d.aclMu.Lock()
	cancels := make([]context.CancelFunc, 0, len(d.hostPTYStreams))
	for id, fn := range d.hostPTYStreams {
		if fn != nil {
			cancels = append(cancels, fn)
		}
		delete(d.hostPTYStreams, id)
	}
	d.aclMu.Unlock()
	for _, fn := range cancels {
		fn()
	}
}

func (d *Daemon) persistRevocations() {
	if strings.TrimSpace(d.cfg.StateDir) == "" {
		return
	}
	d.revocationSaveMu.Lock()
	defer d.revocationSaveMu.Unlock()

	d.aclMu.Lock()
	snap := snapshotRevocationsLocked(d.revokedGrants, d.revokedShares)
	d.aclMu.Unlock()

	if err := saveRevocations(d.cfg.StateDir, snap); err != nil {
		log.Printf("netd: warning: failed to persist %s: %v", revocationsFile, err)
	}
}

func (d *Daemon) registerGrantStream(payload *proto.GrantTicketPayload, stream quic.Stream, cancel context.CancelFunc) (*activeGrantStream, error) {
	nowUnix := time.Now().Unix()
	d.aclMu.Lock()
	defer d.aclMu.Unlock()

	if payload.GrantID != "" {
		if entry, ok := d.revokedGrants[payload.GrantID]; ok && (entry.ExpiresAt == 0 || nowUnix <= entry.ExpiresAt) {
			return nil, errors.New("grant has been revoked")
		}
	}
	if payload.ShareCodeID != "" {
		if entry, ok := d.revokedShares[payload.ShareCodeID]; ok && (entry.ExpiresAt == 0 || nowUnix <= entry.ExpiresAt) {
			return nil, errors.New("share code has been revoked")
		}
	}
	if payload.MaxSessions > 0 && payload.GrantID != "" {
		active := 0
		for _, gs := range d.grantStreams {
			if gs.grantID == payload.GrantID {
				active++
			}
		}
		if active >= payload.MaxSessions {
			return nil, fmt.Errorf("grant max concurrent sessions (%d) reached", payload.MaxSessions)
		}
	}

	d.nextStreamSeq++
	reg := &activeGrantStream{
		id:      d.nextStreamSeq,
		grantID: payload.GrantID,
		shareID: payload.ShareCodeID,
		cancel:  cancel,
		stream:  stream,
	}
	if d.grantStreams == nil {
		d.grantStreams = make(map[uint64]*activeGrantStream)
	}
	d.grantStreams[reg.id] = reg
	return reg, nil
}

func (d *Daemon) unregisterGrantStream(id uint64) {
	d.aclMu.Lock()
	delete(d.grantStreams, id)
	d.aclMu.Unlock()
}

// RevokeGrantOrShare records revocation locally (persisted atomically to revocations.json when StateDir is set)
// with a bounded expiry horizon (MaxGrantTicketTTL + GrantTicketRevocationSkew) and immediately force-closes
// any active QUIC streams, PTY sessions, and resumable streams using it.
func (d *Daemon) RevokeGrantOrShare(grantID, shareID string) int {
	return d.revokeGrantOrShareWithExpiry(grantID, shareID, proto.RevocationExpiryUnix(time.Now(), nil))
}

func (d *Daemon) revokeGrantOrShareWithExpiry(grantID, shareID string, expiresAt int64) int {
	grantID = strings.TrimSpace(grantID)
	shareID = strings.TrimSpace(shareID)
	var toKill []*activeGrantStream
	nowUnix := time.Now().Unix()
	changed := false

	d.aclMu.Lock()
	if d.revokedGrants == nil {
		d.revokedGrants = make(map[string]persistedRevocationEntry)
	}
	if d.revokedShares == nil {
		d.revokedShares = make(map[string]persistedRevocationEntry)
	}
	if pruneRevocationMapLocked(d.revokedGrants, nowUnix, maxPersistedRevokedEntries) {
		changed = true
	}
	if pruneRevocationMapLocked(d.revokedShares, nowUnix, maxPersistedRevokedEntries) {
		changed = true
	}
	if grantID != "" && mergeRevocationEntryLocked(d.revokedGrants, grantID, nowUnix, expiresAt) {
		changed = true
	}
	if shareID != "" && mergeRevocationEntryLocked(d.revokedShares, shareID, nowUnix, expiresAt) {
		changed = true
	}
	if pruneRevocationMapLocked(d.revokedGrants, nowUnix, maxPersistedRevokedEntries) {
		changed = true
	}
	if pruneRevocationMapLocked(d.revokedShares, nowUnix, maxPersistedRevokedEntries) {
		changed = true
	}
	for id, gs := range d.grantStreams {
		if (grantID != "" && gs.grantID == grantID) || (shareID != "" && gs.shareID == shareID) {
			toKill = append(toKill, gs)
			delete(d.grantStreams, id)
		}
	}
	d.aclMu.Unlock()

	for _, gs := range toKill {
		if gs.cancel != nil {
			gs.cancel()
		}
		if gs.stream != nil {
			gs.stream.CancelRead(quicErrRevoked)
			gs.stream.CancelWrite(quicErrRevoked)
			_ = gs.stream.Close()
		}
	}

	if d.ptyManager != nil {
		d.ptyManager.RevokeByGrantOrShare(grantID, shareID)
	}
	if d.resumableManager != nil {
		d.resumableManager.RevokeByGrantOrShare(grantID, shareID)
	}

	if changed {
		d.persistRevocations()
	}

	// If we were the grantee of this revoked grant, prune it from local peer directory as well
	if grantID != "" {
		d.stateMu.Lock()
		for pid, p := range d.peers {
			if p.GrantID == grantID && p.IsSharedWithMe {
				delete(d.peers, pid)
				d.removePeerKeyIndexLocked(pid)
			}
		}
		d.stateMu.Unlock()
	}

	return len(toKill)
}

// ReconcileRevocations merges revoked grant and share records delivered via /ws/signal
// peers_snapshot or HTTP directory sync, terminates any matching active sessions, prunes
// expired entries, and atomically persists revocations.json when the store changes.
func (d *Daemon) ReconcileRevocations(grants, shares []proto.RevocationRecord) {
	nowUnix := time.Now().Unix()
	changed := false
	var toKill []*activeGrantStream
	activeGrantIDs := make([]string, 0, len(grants))
	activeShareIDs := make([]string, 0, len(shares))

	d.aclMu.Lock()
	if d.revokedGrants == nil {
		d.revokedGrants = make(map[string]persistedRevocationEntry)
	}
	if d.revokedShares == nil {
		d.revokedShares = make(map[string]persistedRevocationEntry)
	}
	if pruneRevocationMapLocked(d.revokedGrants, nowUnix, maxPersistedRevokedEntries) {
		changed = true
	}
	if pruneRevocationMapLocked(d.revokedShares, nowUnix, maxPersistedRevokedEntries) {
		changed = true
	}
	for _, rec := range grants {
		id := strings.TrimSpace(rec.ID)
		if id == "" {
			continue
		}
		if rec.ExpiresAt == 0 || nowUnix <= rec.ExpiresAt {
			activeGrantIDs = append(activeGrantIDs, id)
		}
		if mergeRevocationEntryLocked(d.revokedGrants, id, nowUnix, rec.ExpiresAt) {
			changed = true
		}
	}
	for _, rec := range shares {
		id := strings.TrimSpace(rec.ID)
		if id == "" {
			continue
		}
		if rec.ExpiresAt == 0 || nowUnix <= rec.ExpiresAt {
			activeShareIDs = append(activeShareIDs, id)
		}
		if mergeRevocationEntryLocked(d.revokedShares, id, nowUnix, rec.ExpiresAt) {
			changed = true
		}
	}
	if pruneRevocationMapLocked(d.revokedGrants, nowUnix, maxPersistedRevokedEntries) {
		changed = true
	}
	if pruneRevocationMapLocked(d.revokedShares, nowUnix, maxPersistedRevokedEntries) {
		changed = true
	}
	for id, gs := range d.grantStreams {
		killGrant := gs.grantID != "" && func() bool {
			e, ok := d.revokedGrants[gs.grantID]
			return ok && (e.ExpiresAt == 0 || nowUnix <= e.ExpiresAt)
		}()
		killShare := gs.shareID != "" && func() bool {
			e, ok := d.revokedShares[gs.shareID]
			return ok && (e.ExpiresAt == 0 || nowUnix <= e.ExpiresAt)
		}()
		if killGrant || killShare {
			toKill = append(toKill, gs)
			delete(d.grantStreams, id)
		}
	}
	d.aclMu.Unlock()

	for _, gs := range toKill {
		if gs.cancel != nil {
			gs.cancel()
		}
		if gs.stream != nil {
			gs.stream.CancelRead(quicErrRevoked)
			gs.stream.CancelWrite(quicErrRevoked)
			_ = gs.stream.Close()
		}
	}
	for _, gid := range activeGrantIDs {
		if d.ptyManager != nil {
			d.ptyManager.RevokeByGrantOrShare(gid, "")
		}
		if d.resumableManager != nil {
			d.resumableManager.RevokeByGrantOrShare(gid, "")
		}
	}
	for _, sid := range activeShareIDs {
		if d.ptyManager != nil {
			d.ptyManager.RevokeByGrantOrShare("", sid)
		}
		if d.resumableManager != nil {
			d.resumableManager.RevokeByGrantOrShare("", sid)
		}
	}
	if changed {
		d.persistRevocations()
	}
}

const (
	grantTicketRefreshCooldown    = 5 * time.Minute
	grantTicketRefreshErrCooldown = 30 * time.Second
)

type ticketRefreshCall struct {
	done chan struct{}
	err  error
}

var errTicketRefreshCooldown = errors.New("grant ticket refresh cooling down")

func (d *Daemon) recordTicketRefreshCooldownLocked(peerID string, updated proto.NodeInfo, exists bool, err error, doneAt time.Time) {
	if d.ticketRefreshNextAt == nil {
		d.ticketRefreshNextAt = make(map[string]time.Time)
	}
	if err != nil {
		d.ticketRefreshNextAt[peerID] = doneAt.Add(grantTicketRefreshErrCooldown)
	} else if !exists {
		delete(d.ticketRefreshNextAt, peerID)
	} else if updated.IsSharedWithMe && updated.GrantTicket != "" &&
		proto.GrantTicketNeedsRefresh(updated.GrantTicket, doneAt, proto.GrantTicketRefreshLeadTime) {
		// Underlying grant is itself within the refresh lead window and cannot be extended past grant.ExpiresAt.
		d.ticketRefreshNextAt[peerID] = doneAt.Add(grantTicketRefreshCooldown)
	} else {
		delete(d.ticketRefreshNextAt, peerID)
	}
}

func (d *Daemon) refreshSharedPeerTicket(ctx context.Context, peerID string) (proto.NodeInfo, bool, error) {
	now := time.Now()
	d.ticketRefreshMu.Lock()
	if flight := d.ticketRefreshFlight; flight != nil {
		d.ticketRefreshMu.Unlock()
		select {
		case <-flight.done:
		case <-ctx.Done():
			return proto.NodeInfo{}, false, ctx.Err()
		}
		var updated proto.NodeInfo
		var exists bool
		if flight.err == nil {
			d.stateMu.RLock()
			updated, exists = d.peers[peerID]
			d.stateMu.RUnlock()
		}
		d.ticketRefreshMu.Lock()
		d.recordTicketRefreshCooldownLocked(peerID, updated, exists, flight.err, time.Now())
		d.ticketRefreshMu.Unlock()
		if flight.err != nil {
			return proto.NodeInfo{}, false, flight.err
		}
		return updated, exists, nil
	}
	if d.ticketRefreshNextAt != nil {
		if nextAt := d.ticketRefreshNextAt[peerID]; !nextAt.IsZero() && now.Before(nextAt) {
			d.ticketRefreshMu.Unlock()
			return proto.NodeInfo{}, false, errTicketRefreshCooldown
		}
	}
	flight := &ticketRefreshCall{done: make(chan struct{})}
	d.ticketRefreshFlight = flight
	d.ticketRefreshMu.Unlock()

	baseCtx := d.ctx
	if baseCtx == nil {
		baseCtx = context.Background()
	}
	refreshCtx, cancelRefresh := context.WithTimeout(baseCtx, 5*time.Second)
	err := d.refreshDirectoryFromServer(refreshCtx)
	cancelRefresh()

	var updated proto.NodeInfo
	var exists bool
	if err == nil {
		d.stateMu.RLock()
		updated, exists = d.peers[peerID]
		d.stateMu.RUnlock()
	}

	doneAt := time.Now()
	d.ticketRefreshMu.Lock()
	d.recordTicketRefreshCooldownLocked(peerID, updated, exists, err, doneAt)
	flight.err = err
	if d.ticketRefreshFlight == flight {
		d.ticketRefreshFlight = nil
	}
	close(flight.done)
	d.ticketRefreshMu.Unlock()

	if err != nil {
		return proto.NodeInfo{}, false, err
	}
	return updated, exists, nil
}

func (d *Daemon) hasSharedPeerTicketNeedingRefresh(now time.Time, lead time.Duration) bool {
	d.stateMu.RLock()
	defer d.stateMu.RUnlock()
	for _, p := range d.peers {
		if p.IsSharedWithMe && p.GrantTicket != "" && proto.GrantTicketNeedsRefresh(p.GrantTicket, now, lead) {
			return true
		}
	}
	return false
}

// ============================================================================
// QUIC Listener, 0ms Instant Relay Dial & Seamless P2P Direct Upgrade
// ============================================================================

func (d *Daemon) acceptQUICLoop() {
	for {
		conn, err := d.quicListener.Accept(d.ctx)
		if err != nil {
			select {
			case <-d.ctx.Done():
				return
			default:
			}
			continue
		}
		var retainedAux *auxSocket
		if d.magicsock != nil {
			if aux := d.magicsock.auxSocketFromAddr(conn.RemoteAddr()); aux != nil {
				if d.magicsock.RetainAuxSocket(aux) {
					retainedAux = aux
				}
			}
		}
		d.wg.Add(1)
		go func(c quic.Connection, aux *auxSocket) {
			defer d.wg.Done()
			if aux != nil && d.magicsock != nil {
				defer d.magicsock.ReleaseAux(aux)
			}
			d.serveInboundConn(c)
		}(conn, retainedAux)
	}
}

func (d *Daemon) serveInboundConn(conn quic.Connection) {
	linkType := connLinkType(conn)
	if callerPub, err := ExtractConnPeerPublicKey(conn.ConnectionState().TLS); err == nil {
		if peer, ok := d.findAnyKnownPeerByPubKey(callerPub); ok {
			d.updatePeerLinkMeta(peer.ID, linkType, displayRemoteAddr(conn.RemoteAddr()), -1, "")
		}
	}

	for {
		stream, err := conn.AcceptStream(d.ctx)
		if err != nil {
			return
		}
		go d.handleInboundStream(conn, stream)
	}
}

const (
	syncDirectUpgradeTimeout = 2000 * time.Millisecond
	bgDirectUpgradeTimeout   = 4 * time.Second
	relayUpgradePunchWait    = 650 * time.Millisecond
)

type directUpgradeFlight struct {
	addr *net.UDPAddr
	done chan struct{}
}

type streamDialPolicy struct {
	preferDirect       bool
	resumablePTY       bool
	coldHeadStart      time.Duration
	relayUpgradeWait   time.Duration
	syncUpgradeTimeout time.Duration
}

func streamPrefersDirect(kind proto.StreamKind) bool {
	switch kind {
	case proto.StreamPeerPTY, proto.StreamHostSSH, proto.StreamSubnetTCP, proto.StreamPeerSFTP, proto.StreamLocalPort:
		return true
	default:
		return false
	}
}

func peerHasFastDirectCandidate(peer proto.NodeInfo) bool {
	for _, ep := range peer.Endpoints {
		switch ep.Kind {
		case "lan", "ipv6", "upnp", "natpmp", "pcp":
			return true
		}
		if ua, err := net.ResolveUDPAddr("udp", ep.Addr); err == nil && ua != nil {
			if udpAddrTier(ua) <= 1 {
				return true
			}
		}
	}
	return false
}

func resolveStreamDialPolicy(req proto.StreamOpenRequest, peer proto.NodeInfo, signalConnected bool, hasLearned bool) streamDialPolicy {
	preferDirect := streamPrefersDirect(req.Kind)
	resumablePTY := (req.Kind == proto.StreamPeerPTY && strings.TrimSpace(req.SessionID) != "") ||
		(req.Resumable && isResumableStreamKind(req.Kind))
	hasFast := hasLearned || peerHasFastDirectCandidate(peer)

	if resumablePTY {
		// Resumable streams (PEER_PTY, HOST_SSH, SUBNET_TCP, PEER_SFTP, STREAM_LOCAL_PORT) support
		// 0ms seamless hot-migration from Relay -> Direct and worse-tier Direct -> better-tier Direct.
		if req.ResumeOffset > 0 {
			headStart := 250 * time.Millisecond
			if !signalConnected {
				headStart = 200 * time.Millisecond
			}
			return streamDialPolicy{
				preferDirect:       true,
				resumablePTY:       true,
				coldHeadStart:      headStart,
				relayUpgradeWait:   0,
				syncUpgradeTimeout: 800 * time.Millisecond,
			}
		}
		headStart := 850 * time.Millisecond
		relayWait := 450 * time.Millisecond
		if !signalConnected {
			headStart = 300 * time.Millisecond
			relayWait = 250 * time.Millisecond
		} else if hasFast {
			headStart = 650 * time.Millisecond
		}
		return streamDialPolicy{
			preferDirect:       true,
			resumablePTY:       true,
			coldHeadStart:      headStart,
			relayUpgradeWait:   relayWait,
			syncUpgradeTimeout: 1200 * time.Millisecond,
		}
	}

	if preferDirect {
		// Non-migratable interactive/bulk streams (HOST_SSH, SUBNET_TCP, PEER_SFTP, or legacy
		// non-resumable PEER_PTY) stay pinned on their initial QUIC connection until closed, so
		// give them a bounded head-start to land on LinkDirect without multi-second stalls.
		headStart := 1200 * time.Millisecond
		if !signalConnected {
			headStart = 350 * time.Millisecond
		} else if hasFast {
			headStart = 900 * time.Millisecond
		}
		return streamDialPolicy{
			preferDirect:       true,
			resumablePTY:       false,
			coldHeadStart:      headStart,
			relayUpgradeWait:   relayUpgradePunchWait,
			syncUpgradeTimeout: syncDirectUpgradeTimeout,
		}
	}

	// Background/diagnostic streams (PEER_METRICS, PING_DIAG)
	headStart := 600 * time.Millisecond
	if !signalConnected {
		headStart = 350 * time.Millisecond
	}
	return streamDialPolicy{
		preferDirect:       false,
		resumablePTY:       false,
		coldHeadStart:      headStart,
		relayUpgradeWait:   0,
		syncUpgradeTimeout: 0,
	}
}

func (d *Daemon) OpenPeerStream(ctx context.Context, peerID string, req proto.StreamOpenRequest) (*trackedStream, proto.StreamOpenResponse, error) {
	if d.IsHibernated() {
		d.WakeOnDemand(ctx)
	}
	if isResumableStreamKind(req.Kind) && !req.Resumable {
		req.Resumable = true
		if sanitizePTYSessionID(req.SessionID) == "" {
			req.SessionID = newResumableSessionID()
		}
		leg, resp, err := d.openRawPeerStream(ctx, peerID, req)
		if err != nil {
			return nil, resp, err
		}
		if !resp.Resumable {
			return leg, resp, nil
		}
		cs := newResumableClientStream(d, strings.TrimSpace(peerID), req, leg, resp)
		return &trackedStream{
			resumable: cs,
			entry:     leg.entry,
		}, resp, nil
	}
	return d.openRawPeerStream(ctx, peerID, req)
}

func (d *Daemon) openRawPeerStream(ctx context.Context, peerID string, req proto.StreamOpenRequest) (*trackedStream, proto.StreamOpenResponse, error) {
	if d.IsHibernated() {
		return nil, proto.StreamOpenResponse{}, errors.New("daemon is hibernated")
	}
	peerID = strings.TrimSpace(peerID)
	if peerID != "" && peerID == d.SelfNodeID() {
		return nil, proto.StreamOpenResponse{}, errors.New(errSelfPeerTunnel)
	}
	d.stateMu.RLock()
	peer, ok := d.peers[peerID]
	keyConflict := d.peerKeyConflict[peerID]
	d.stateMu.RUnlock()
	if !ok {
		return nil, proto.StreamOpenResponse{}, fmt.Errorf("unknown peer %q", peerID)
	}
	if keyConflict {
		return nil, proto.StreamOpenResponse{}, errors.New("安全拦截：检测到对端节点 Ed25519 公钥指纹异常变更（疑似中间人篡改），已阻断连接")
	}
	if peer.PendingApproval {
		return nil, proto.StreamOpenResponse{}, errors.New("该设备正在等待机主审批放行，暂不可建立数据连接")
	}
	if peer.IsSharedWithMe && req.GrantTicket == "" && peer.GrantTicket != "" {
		if d.signalConnected.Load() && proto.GrantTicketNeedsRefresh(peer.GrantTicket, time.Now(), proto.GrantTicketRefreshLeadTime) {
			refreshed, exists, rerr := d.refreshSharedPeerTicket(ctx, peerID)
			if rerr == nil {
				if !exists {
					return nil, proto.StreamOpenResponse{}, fmt.Errorf("shared peer %q access has been revoked or expired", peerID)
				}
				peer = refreshed
				if peer.IsSharedWithMe && peer.GrantTicket == "" {
					return nil, proto.StreamOpenResponse{}, fmt.Errorf("shared peer %q grant ticket unavailable", peerID)
				}
			}
		}
		req.GrantTicket = peer.GrantTicket
	}

	hasLearned := d.magicsock != nil && d.magicsock.learnedCandidateAddr(peerID) != nil
	policy := resolveStreamDialPolicy(req, peer, d.signalConnected.Load(), hasLearned)
	var entry *peerConnEntry
	var rawStream quic.Stream
	var err error

	for attempt := 0; attempt < 2; attempt++ {
		entry, err = d.getOrDialPeer(ctx, peer, policy)
		if err != nil {
			d.updatePeerLinkMeta(peerID, proto.LinkDisconnected, "", -1, err.Error())
			return nil, proto.StreamOpenResponse{}, err
		}
		openCtx, cancelOpen := context.WithTimeout(ctx, 8*time.Second)
		rawStream, err = entry.conn.OpenStreamSync(openCtx)
		cancelOpen()
		if err == nil {
			break
		}
		// Evict broken cached connection and retry once
		d.evictConnEntry(peerID, entry)
		entry.release()
		entry = nil
	}
	if err != nil {
		d.updatePeerLinkMeta(peerID, proto.LinkDisconnected, "", -1, err.Error())
		return nil, proto.StreamOpenResponse{}, fmt.Errorf("open quic stream to %s: %w", peerID, err)
	}

	ts := &trackedStream{
		BufferedStream: NewBufferedStream(rawStream),
		entry:          entry,
	}

	if err := WriteJSONLine(ts, req); err != nil {
		d.evictConnEntry(peerID, entry)
		_ = ts.Close()
		return nil, proto.StreamOpenResponse{}, fmt.Errorf("send stream header: %w", err)
	}

	_ = ts.SetReadDeadline(time.Now().Add(12 * time.Second))
	var resp proto.StreamOpenResponse
	if err := ReadJSONLine(ts.br, maxControlHeaderBytes, &resp); err != nil {
		d.evictConnEntry(peerID, entry)
		_ = ts.Close()
		return nil, proto.StreamOpenResponse{}, fmt.Errorf("read stream response: %w", err)
	}
	_ = ts.SetReadDeadline(time.Time{})

	// Always report the exact linkType of the QUIC connection carrying this stream,
	// even if activeConns concurrently upgrades from LinkRelay to LinkDirect.
	resp.LinkType = entry.linkType
	if !resp.OK {
		errMsg := resp.Error
		if errMsg == "" {
			errMsg = "remote peer rejected stream"
		}
		d.updatePeerLinkMeta(peerID, entry.linkType, entry.remoteAddr, -1, errMsg)
		_ = ts.Close()
		if entry.conn.Context().Err() != nil {
			d.evictConnEntry(peerID, entry)
		}
		return nil, resp, errors.New(errMsg)
	}

	if activeLT, activeRA := d.ActivePeerLink(peerID); activeLT == proto.LinkDirect {
		d.updatePeerLinkMeta(peerID, activeLT, activeRA, -1, "")
	} else {
		d.updatePeerLinkMeta(peerID, entry.linkType, entry.remoteAddr, -1, "")
	}
	return ts, resp, nil
}

func (d *Daemon) peerDialMutex(peerID string) *sync.Mutex {
	d.connMu.Lock()
	defer d.connMu.Unlock()
	m, ok := d.dialLocks[peerID]
	if !ok {
		m = &sync.Mutex{}
		d.dialLocks[peerID] = m
	}
	return m
}

func (d *Daemon) evictConnEntry(peerID string, target *peerConnEntry) {
	d.connMu.Lock()
	if cur, ok := d.activeConns[peerID]; ok && cur == target {
		delete(d.activeConns, peerID)
	}
	d.connMu.Unlock()
	if target != nil {
		target.startDrain()
	}
}

func (d *Daemon) reacquireAfterSyncUpgrade(peerID string, fallback *peerConnEntry) *peerConnEntry {
	d.connMu.Lock()
	defer d.connMu.Unlock()
	if cur := d.activeConns[peerID]; cur != nil && cur != fallback && cur.linkType == proto.LinkDirect && cur.acquire() {
		return cur
	}
	if fallback != nil && fallback.acquire() {
		return fallback
	}
	if cur := d.activeConns[peerID]; cur != nil && cur.acquire() {
		return cur
	}
	return nil
}

func (d *Daemon) resolveAcquiredConn(ctx context.Context, peer proto.NodeInfo, cur *peerConnEntry, policy streamDialPolicy) *peerConnEntry {
	if cur.linkType == proto.LinkDirect {
		// If MagicSock already verified a strictly better direct path (e.g., LAN Tier-0 over WAN Tier-2,
		// or primary socket over Birthday aux), upgrade before non-migratable streams or in background.
		if directAddr, _, _, usesAux, ok := d.magicsock.VerifiedUDPPath(peer.ID, directPathFreshDuration); ok && shouldUpgradeExistingConn(cur, directAddr, usesAux) {
			if policy.preferDirect && !policy.resumablePTY && policy.syncUpgradeTimeout > 0 {
				cur.release()
				upCtx, cancel := context.WithTimeout(ctx, policy.syncUpgradeTimeout)
				d.tryUpgradeToDirect(upCtx, peer.ID, directAddr)
				cancel()
				return d.reacquireAfterSyncUpgrade(peer.ID, cur)
			}
			go d.tryUpgradeToDirect(d.ctx, peer.ID, directAddr)
		}
		return cur
	}
	if cur.linkType != proto.LinkRelay {
		return cur
	}
	if !policy.preferDirect {
		if directAddr, _, ok := d.magicsock.VerifiedUDPAddr(peer.ID, directPathFreshDuration); ok {
			go d.tryUpgradeToDirect(d.ctx, peer.ID, directAddr)
		} else {
			d.triggerHolePunch(peer)
		}
		return cur
	}

	// If a verified direct UDP path is already warm, try a bounded synchronous QUIC handshake so
	// interactive streams land directly on LinkDirect immediately.
	if directAddr, _, ok := d.magicsock.VerifiedUDPAddr(peer.ID, directPathFreshDuration); ok {
		cur.release()
		upTimeout := policy.syncUpgradeTimeout
		if upTimeout <= 0 {
			upTimeout = syncDirectUpgradeTimeout
		}
		upCtx, cancel := context.WithTimeout(ctx, upTimeout)
		d.tryUpgradeToDirect(upCtx, peer.ID, directAddr)
		cancel()
		return d.reacquireAfterSyncUpgrade(peer.ID, cur)
	}

	// When policy disables synchronous relay punch wait (e.g. mid-session PTY reattach),
	// trigger background punching without stalling stream creation.
	if policy.relayUpgradeWait <= 0 {
		d.triggerHolePunchForUpgrade(peer)
		return cur
	}

	// Non-migratable streams (HOST_SSH, SUBNET_TCP, PEER_SFTP, non-resumable PEER_PTY) cannot leave
	// a Relay quic.Connection once opened; wait briefly for hole-punching before pinning on Relay.
	if len(peer.Endpoints) > 0 || d.magicsock.learnedCandidateAddr(peer.ID) != nil {
		cur.release()
		d.triggerHolePunchForUpgrade(peer)
		waitCtx, cancelWait := context.WithTimeout(ctx, policy.relayUpgradeWait)
		fastAddr, werr := d.magicsock.WaitDirectAddr(waitCtx, peer.ID)
		cancelWait()
		if werr == nil && fastAddr != nil {
			upCtx, cancelUp := context.WithTimeout(ctx, policy.syncUpgradeTimeout)
			d.tryUpgradeToDirect(upCtx, peer.ID, fastAddr)
			cancelUp()
		}
		return d.reacquireAfterSyncUpgrade(peer.ID, cur)
	}

	d.triggerHolePunch(peer)
	return cur
}

func (d *Daemon) getOrDialPeer(ctx context.Context, peer proto.NodeInfo, policy streamDialPolicy) (*peerConnEntry, error) {
	// Fast path: reuse warm QUIC connection (upgrading Relay/worse-Direct when appropriate)
	d.connMu.Lock()
	cur := d.activeConns[peer.ID]
	acquired := cur != nil && cur.acquire()
	d.connMu.Unlock()
	if acquired {
		if resolved := d.resolveAcquiredConn(ctx, peer, cur, policy); resolved != nil {
			return resolved, nil
		}
		if ctx.Err() != nil {
			return nil, ctx.Err()
		}
	}

	// Serialize concurrent connection dials to the same peer
	pm := d.peerDialMutex(peer.ID)
	pm.Lock()
	defer pm.Unlock()

	d.connMu.Lock()
	cur = d.activeConns[peer.ID]
	acquired = cur != nil && cur.acquire()
	d.connMu.Unlock()
	if acquired {
		if resolved := d.resolveAcquiredConn(ctx, peer, cur, policy); resolved != nil {
			return resolved, nil
		}
		if ctx.Err() != nil {
			return nil, ctx.Err()
		}
	}

	expectedPub, ok := d.lookupPeerPublicKey(peer.ID)
	if !ok {
		var err error
		expectedPub, err = DecodeEd25519PublicKey(peer.PublicKey)
		if err != nil {
			return nil, fmt.Errorf("invalid peer public key for %s: %w", peer.ID, err)
		}
	}

	// Step 1: If we already have a verified direct UDP address (lastPong < 35s), dial QUIC directly!
	if directAddr, rtt, ok := d.magicsock.VerifiedUDPAddr(peer.ID, directPathFreshDuration); ok {
		directCtx, cancel := context.WithTimeout(ctx, 3*time.Second)
		conn, retainedAux, remoteUDP, derr := d.dialQUICWithAux(directCtx, peer.ID, directAddr, expectedPub)
		cancel()
		if derr == nil {
			entry := d.installActiveConn(peer.ID, conn, proto.LinkDirect, remoteUDP.String(), remoteUDP, retainedAux, rtt)
			if entry.acquire() {
				return entry, nil
			}
		} else {
			d.magicsock.InvalidatePeerDirect(peer.ID)
		}
	}

	// Trigger punch_request over signaling WSS + UDP SMDC Disco hole-punching in background
	// (also wakes target node's /relay WebSocket via punch_start!)
	d.triggerHolePunch(peer)

	// Step 1.5: Policy-driven adaptive P2P Direct Head-Start!
	directOnly := d.GetNetPreferences().DirectOnly
	relayAllowed := !directOnly && d.magicsock.HasRelay()

	var headStartElapsed time.Duration
	hasDirectCandidates := len(peer.Endpoints) > 0 || d.magicsock.learnedCandidateAddr(peer.ID) != nil
	if hasDirectCandidates && relayAllowed && policy.coldHeadStart > 0 {
		tHead := time.Now()
		hsCtx, cancelHS := context.WithTimeout(ctx, policy.coldHeadStart)
		fastAddr, hsErr := d.magicsock.WaitDirectAddr(hsCtx, peer.ID)
		cancelHS()
		headStartElapsed = time.Since(tHead)
		if hsErr == nil && fastAddr != nil {
			directCtx, cancelDirect := context.WithTimeout(ctx, 3*time.Second)
			conn, retainedAux, remoteUDP, derr := d.dialQUICWithAux(directCtx, peer.ID, fastAddr, expectedPub)
			cancelDirect()
			if derr == nil {
				_, rtt, _ := d.magicsock.VerifiedUDPAddr(peer.ID, directPathFreshDuration)
				entry := d.installActiveConn(peer.ID, conn, proto.LinkDirect, remoteUDP.String(), remoteUDP, retainedAux, rtt)
				if entry.acquire() {
					return entry, nil
				}
			}
		}
	}

	// Step 2: Relay fallback! If relay is allowed and direct head-start did not yield a path yet,
	// dial QUIC over RelayAddr (stateless UDP relay preferred, WSS /relay fallback) while punch continues in background.
	var lastRelayErr error
	if relayAllowed {
		relayDst := RelayAddr{NodeID: peer.ID}
		for relayAttempt := 0; relayAttempt < 2; relayAttempt++ {
			if relayAttempt == 1 {
				// Before second relay attempt, check if direct UDP punch succeeded in the meantime!
				if directAddr, rtt, ok := d.magicsock.VerifiedUDPAddr(peer.ID, directPathFreshDuration); ok {
					directCtx, cancelDirect := context.WithTimeout(ctx, 2500*time.Millisecond)
					conn, retainedAux, remoteUDP, derr := d.dialQUICWithAux(directCtx, peer.ID, directAddr, expectedPub)
					cancelDirect()
					if derr == nil {
						entry := d.installActiveConn(peer.ID, conn, proto.LinkDirect, remoteUDP.String(), remoteUDP, retainedAux, rtt)
						if entry.acquire() {
							return entry, nil
						}
					}
				}
				d.magicsock.ForceReconnectRelay()
				timer := time.NewTimer(250 * time.Millisecond)
				select {
				case <-ctx.Done():
					timer.Stop()
					return nil, ctx.Err()
				case <-timer.C:
				}
			}
			relayCtx, cancel := context.WithTimeout(ctx, 4*time.Second)
			rConn, rerr := d.dialQUIC(relayCtx, peer.ID, relayDst, expectedPub)
			cancel()
			if rerr == nil {
				entry := d.installActiveConn(peer.ID, rConn, proto.LinkRelay, relayDst.String(), nil, nil, -1)
				// Watch for direct P2P upgrade in background: if the initial punch burst races with
				// signaling/NAT opening, fire one follow-up punch after 3.5s before relying on recovery loop.
				go func(p proto.NodeInfo) {
					wait1Ctx, cancel1 := context.WithTimeout(d.ctx, 3500*time.Millisecond)
					addr, err := d.magicsock.WaitDirectAddr(wait1Ctx, p.ID)
					cancel1()
					if err == nil && addr != nil {
						d.tryUpgradeToDirect(d.ctx, p.ID, addr)
						return
					}
					if d.ctx.Err() != nil {
						return
					}
					if lt, _ := d.ActivePeerLink(p.ID); lt != proto.LinkRelay {
						return
					}
					d.stateMu.RLock()
					latestPeer, ok := d.peers[p.ID]
					d.stateMu.RUnlock()
					if !ok || !latestPeer.Online || latestPeer.PendingApproval {
						return
					}
					d.triggerHolePunchForUpgrade(latestPeer)
					wait2Ctx, cancel2 := context.WithTimeout(d.ctx, 12*time.Second)
					addr, err = d.magicsock.WaitDirectAddr(wait2Ctx, p.ID)
					cancel2()
					if err == nil && addr != nil {
						d.tryUpgradeToDirect(d.ctx, p.ID, addr)
					}
				}(peer)

				if entry.acquire() {
					return entry, nil
				}
			}
			lastRelayErr = rerr
		}
	}

	// Step 3: Direct P2P wait (when DirectOnly, no relay is configured, or relay temporarily failed)
	waitDur := 6 * time.Second
	if directOnly {
		waitDur = 4500 * time.Millisecond
	} else if lastRelayErr != nil {
		waitDur = 3500 * time.Millisecond
	} else if !d.signalConnected.Load() && len(peer.Endpoints) > 0 {
		waitDur = 300 * time.Millisecond
	}
	if headStartElapsed > 0 && waitDur > headStartElapsed {
		waitDur -= headStartElapsed
	}
	waitCtx, cancelWait := context.WithTimeout(ctx, waitDur)
	punchedAddr, werr := d.magicsock.WaitDirectAddr(waitCtx, peer.ID)
	cancelWait()

	var candidateAddrs []*net.UDPAddr
	seenCand := make(map[string]bool)
	appendCandidate := func(ua *net.UDPAddr) {
		if ua == nil || ua.Port <= 0 || ua.Port > 65535 {
			return
		}
		norm := canonicalizeUDPAddr(ua)
		key := norm.String()
		if !seenCand[key] {
			seenCand[key] = true
			candidateAddrs = append(candidateAddrs, norm)
		}
	}
	if werr == nil && punchedAddr != nil {
		appendCandidate(punchedAddr)
	}
	for _, ep := range peer.Endpoints {
		if ua, err := net.ResolveUDPAddr("udp", ep.Addr); err == nil && ua != nil {
			appendCandidate(ua)
		}
	}

	if len(candidateAddrs) == 0 && lastRelayErr == nil {
		if directOnly {
			return nil, fmt.Errorf("已开启「仅允许 P2P 直连」模式，未发现对端 %s 可直连候选地址", peer.ID)
		}
		return nil, fmt.Errorf("unreachable peer %s: no direct path and no relay available", peer.ID)
	}

	var lastDirectAddr *net.UDPAddr
	var lastDirectErr error
	for _, cand := range candidateAddrs {
		if ctx.Err() != nil {
			break
		}
		dialCtx, cancelDial := context.WithTimeout(ctx, 3500*time.Millisecond)
		conn, retainedAux, remoteUDP, derr := d.dialQUICWithAux(dialCtx, peer.ID, cand, expectedPub)
		cancelDial()
		if derr == nil {
			_, rtt, _ := d.magicsock.VerifiedUDPAddr(peer.ID, directPathFreshDuration)
			entry := d.installActiveConn(peer.ID, conn, proto.LinkDirect, remoteUDP.String(), remoteUDP, retainedAux, rtt)
			if !entry.acquire() {
				return nil, errors.New("connection closed immediately after dial")
			}
			return entry, nil
		}
		lastDirectAddr = cand
		lastDirectErr = derr
	}

	// Step 4: Final fast Relay retry in case target peer finished reconnecting /relay during Step 3
	if relayAllowed && ctx.Err() == nil {
		relayDst := RelayAddr{NodeID: peer.ID}
		relayCtx, cancel := context.WithTimeout(ctx, 3*time.Second)
		rConn, rerr := d.dialQUIC(relayCtx, peer.ID, relayDst, expectedPub)
		cancel()
		if rerr == nil {
			entry := d.installActiveConn(peer.ID, rConn, proto.LinkRelay, relayDst.String(), nil, nil, -1)
			if entry.acquire() {
				return entry, nil
			}
		}
		lastRelayErr = rerr
	}

	if lastDirectErr != nil {
		if directOnly {
			return nil, fmt.Errorf("已开启「仅允许 P2P 直连」模式，未能打通直连路径 (%s): %v", lastDirectAddr, lastDirectErr)
		}
		msg := fmt.Sprintf("dial direct quic to %s (%s): %v", peer.ID, lastDirectAddr, lastDirectErr)
		if lastRelayErr != nil {
			msg += fmt.Sprintf(" (relay fallback also failed: %v)", lastRelayErr)
		}
		if runtime.GOOS == "darwin" && strings.Contains(strings.ToLower(lastDirectErr.Error()), "no route to host") {
			msg += " — 请检查两台 Mac 的「系统设置 → 隐私与安全性 → 本地网络」是否已允许 SSH Mon 访问局域网"
		}
		return nil, errors.New(msg)
	}
	if lastRelayErr != nil {
		return nil, fmt.Errorf("dial relay quic to %s: %w", peer.ID, lastRelayErr)
	}
	return nil, fmt.Errorf("unreachable peer %s: no direct path and no relay available", peer.ID)
}

func (d *Daemon) dialQUICWithAux(ctx context.Context, peerID string, addr net.Addr, expectedPub ed25519.PublicKey) (quic.Connection, *auxSocket, *net.UDPAddr, error) {
	var retainedAux *auxSocket
	var remoteUDP *net.UDPAddr
	if ua, ok := addr.(*net.UDPAddr); ok && ua != nil {
		remoteUDP = canonicalizeUDPAddr(ua)
		addr = remoteUDP
		if d.magicsock != nil {
			retainedAux = d.magicsock.RetainAuxForAddr(peerID, remoteUDP)
			if retainedAux != nil {
				addr = retainedAux.packetAddr(remoteUDP)
			}
		}
	}
	conn, err := d.dialQUIC(ctx, peerID, addr, expectedPub)
	if err != nil {
		if retainedAux != nil && d.magicsock != nil {
			d.magicsock.ReleaseAux(retainedAux)
		}
		return nil, nil, nil, err
	}
	return conn, retainedAux, remoteUDP, nil
}

func (d *Daemon) dialQUIC(ctx context.Context, peerID string, addr net.Addr, expectedPub ed25519.PublicKey) (quic.Connection, error) {
	qCfg := directQUICConfig()
	if isRelayAddr(addr) {
		qCfg = relayQUICConfig()
	} else {
		switch a := addr.(type) {
		case *net.UDPAddr:
			addr = canonicalizeUDPAddr(a)
		case auxUDPAddr:
			if a.UDP != nil {
				addr = auxUDPAddr{UDP: canonicalizeUDPAddr(a.UDP), aux: a.aux}
			}
		case *auxUDPAddr:
			if a != nil && a.UDP != nil {
				addr = auxUDPAddr{UDP: canonicalizeUDPAddr(a.UDP), aux: a.aux}
			}
		}
	}
	if d.magicsock != nil {
		if oobAddr := d.magicsock.toOOBUDPAddr(addr); oobAddr != nil {
			addr = oobAddr
		}
	}
	clientTLS, err := BuildClientTLSConfigWithCache(d.tlsCert, peerID, expectedPub, d.tlsSessionCache)
	if err != nil {
		return nil, err
	}
	conn, err := d.quicTransport.Dial(ctx, addr, clientTLS, qCfg)
	if err != nil {
		return nil, err
	}
	// Accept any reverse streams peer might open on this connection
	d.wg.Add(1)
	go func() {
		defer d.wg.Done()
		d.serveInboundConn(conn)
	}()
	return conn, nil
}

func pathTierForUDPAddr(addr *net.UDPAddr) int {
	if addr == nil {
		return 3
	}
	return udpAddrTier(addr)
}

// shouldUpgradeExistingConn reports whether an active live connection should be upgraded to
// targetAddr (Relay -> Direct, worse-tier Direct -> better-tier Direct, or Birthday aux -> primary).
func shouldUpgradeExistingConn(cur *peerConnEntry, targetAddr *net.UDPAddr, targetUsesAux bool) bool {
	if cur == nil || targetAddr == nil || cur.conn.Context().Err() != nil || cur.draining.Load() {
		return false
	}
	if cur.linkType == proto.LinkRelay {
		return true
	}
	if cur.linkType != proto.LinkDirect {
		return false
	}
	newTier := pathTierForUDPAddr(targetAddr)
	if newTier < cur.pathTier {
		return true
	}
	if cur.usesAux && !targetUsesAux && newTier <= cur.pathTier {
		return true
	}
	return false
}

func (d *Daemon) makeUnsubDirectUpgrade(peerID string, ch chan struct{}) func() {
	return func() {
		d.connMu.Lock()
		subs := d.directUpgradeSubs[peerID]
		for i, s := range subs {
			if s == ch {
				d.directUpgradeSubs[peerID] = append(subs[:i], subs[i+1:]...)
				break
			}
		}
		if len(d.directUpgradeSubs[peerID]) == 0 {
			delete(d.directUpgradeSubs, peerID)
		}
		d.connMu.Unlock()
	}
}

// subscribeDirectUpgrade registers a one-shot channel closed as soon as peerID upgrades onto LinkDirect.
func (d *Daemon) subscribeDirectUpgrade(peerID string) (<-chan struct{}, func()) {
	return d.subscribeConnUpgrade(peerID, nil)
}

// subscribeConnUpgrade registers a one-shot channel closed when peerID installs a strictly better
// LinkDirect connection than currentEntry (Relay -> Direct, worse-tier Direct -> better-tier Direct,
// or Birthday aux -> primary).
func (d *Daemon) subscribeConnUpgrade(peerID string, currentEntry *peerConnEntry) (<-chan struct{}, func()) {
	ch := make(chan struct{})
	d.connMu.Lock()
	cur := d.activeConns[peerID]
	alreadyBetter := false
	if cur != nil && cur != currentEntry && cur.linkType == proto.LinkDirect && cur.conn.Context().Err() == nil && !cur.draining.Load() {
		if currentEntry == nil || currentEntry.linkType != proto.LinkDirect {
			alreadyBetter = true
		} else if cur.pathTier < currentEntry.pathTier {
			alreadyBetter = true
		} else if currentEntry.usesAux && !cur.usesAux && cur.pathTier <= currentEntry.pathTier {
			alreadyBetter = true
		}
	}
	if alreadyBetter {
		close(ch)
		d.connMu.Unlock()
		return ch, func() {}
	}
	d.directUpgradeSubs[peerID] = append(d.directUpgradeSubs[peerID], ch)
	d.connMu.Unlock()

	return ch, d.makeUnsubDirectUpgrade(peerID, ch)
}

// SubscribePeerLinkUpgrade registers a one-shot channel closed as soon as peerID upgrades to a
// better LinkDirect connection than (currentLink, currentRemoteAddr).
func (d *Daemon) SubscribePeerLinkUpgrade(peerID string, currentLink proto.LinkType, currentRemoteAddr string) (<-chan struct{}, func()) {
	ch := make(chan struct{})
	curTier := 3
	if currentLink == proto.LinkDirect {
		if ua, err := net.ResolveUDPAddr("udp", currentRemoteAddr); err == nil && ua != nil {
			curTier = pathTierForUDPAddr(ua)
		} else {
			curTier = 2
		}
	}

	d.connMu.Lock()
	cur := d.activeConns[peerID]
	alreadyBetter := false
	if cur != nil && cur.linkType == proto.LinkDirect && cur.conn.Context().Err() == nil && !cur.draining.Load() {
		if currentLink != proto.LinkDirect {
			alreadyBetter = true
		} else if cur.pathTier < curTier {
			alreadyBetter = true
		} else if currentRemoteAddr != "" && cur.remoteAddr != currentRemoteAddr && !cur.usesAux && cur.pathTier <= curTier {
			alreadyBetter = true
		}
	}
	if alreadyBetter {
		close(ch)
		d.connMu.Unlock()
		return ch, func() {}
	}
	d.directUpgradeSubs[peerID] = append(d.directUpgradeSubs[peerID], ch)
	d.connMu.Unlock()

	return ch, d.makeUnsubDirectUpgrade(peerID, ch)
}

func (d *Daemon) installActiveConn(peerID string, conn quic.Connection, linkType proto.LinkType, remoteAddr string, remoteUDP *net.UDPAddr, retainedAux *auxSocket, rtt time.Duration) *peerConnEntry {
	if linkType == proto.LinkDirect && remoteUDP == nil && remoteAddr != "" {
		if ua, err := net.ResolveUDPAddr("udp", remoteAddr); err == nil && ua != nil {
			remoteUDP = canonicalizeUDPAddr(ua)
		}
	}
	tier := 3
	if linkType == proto.LinkDirect {
		tier = pathTierForUDPAddr(remoteUDP)
	}
	var onClose func()
	if retainedAux != nil && d.magicsock != nil {
		ms := d.magicsock
		aux := retainedAux
		onClose = func() {
			ms.ReleaseAux(aux)
		}
	}
	entry := &peerConnEntry{
		conn:       conn,
		linkType:   linkType,
		remoteAddr: remoteAddr,
		remoteUDP:  remoteUDP,
		pathTier:   tier,
		usesAux:    retainedAux != nil,
		onClose:    onClose,
	}

	var old *peerConnEntry
	var notifySubs []chan struct{}
	d.connMu.Lock()
	old = d.activeConns[peerID]
	oldLive := old != nil && old.conn.Context().Err() == nil && !old.draining.Load()
	// Never downgrade an already healthy LinkDirect connection to LinkRelay or a worse direct tier!
	if oldLive && old.linkType == proto.LinkDirect {
		if linkType == proto.LinkRelay {
			d.connMu.Unlock()
			entry.startDrain()
			return old
		}
		if linkType == proto.LinkDirect && (old.pathTier < entry.pathTier || (old.pathTier == entry.pathTier && !old.usesAux && entry.usesAux)) {
			d.connMu.Unlock()
			entry.startDrain()
			return old
		}
	}

	isUpgrade := false
	if linkType == proto.LinkDirect {
		if !oldLive || old.linkType != proto.LinkDirect {
			isUpgrade = true
		} else if entry.pathTier < old.pathTier {
			isUpgrade = true
		} else if old.usesAux && !entry.usesAux && entry.pathTier <= old.pathTier {
			isUpgrade = true
		}
	}

	d.activeConns[peerID] = entry
	if isUpgrade {
		notifySubs = d.directUpgradeSubs[peerID]
		delete(d.directUpgradeSubs, peerID)
	}
	d.connMu.Unlock()

	if old != nil && old != entry {
		old.startDrain()
	}
	for _, ch := range notifySubs {
		close(ch)
	}
	// If this connection retains a Birthday aux socket, watch for natural QUIC termination
	// (e.g. MaxIdleTimeout or remote close) so ReleaseAux runs deterministically without leaking FDs.
	if entry.onClose != nil {
		d.wg.Add(1)
		go func(pid string, e *peerConnEntry) {
			defer d.wg.Done()
			<-e.conn.Context().Done()
			d.connMu.Lock()
			if d.activeConns[pid] == e {
				delete(d.activeConns, pid)
			}
			d.connMu.Unlock()
			e.closeGracefully()
		}(peerID, entry)
	}

	rttMS := int64(-1)
	if rtt > 0 {
		rttMS = rtt.Milliseconds()
		if rttMS == 0 {
			rttMS = 1
		}
	}
	d.updatePeerLinkMeta(peerID, linkType, remoteAddr, rttMS, "")
	return entry
}

func (d *Daemon) onDirectReady(peerID string, addr *net.UDPAddr, rtt time.Duration) {
	if addr == nil {
		return
	}
	usesAux := false
	if d.magicsock != nil {
		if best, _, _, pinnedAux, ok := d.magicsock.VerifiedUDPPath(peerID, directPathFreshDuration); ok && udpAddrEqual(best, addr) {
			usesAux = pinnedAux
		}
	}

	d.connMu.Lock()
	cur := d.activeConns[peerID]
	curLive := cur != nil && cur.conn.Context().Err() == nil && !cur.draining.Load()
	matchesActiveDirect := curLive && cur.linkType == proto.LinkDirect && (cur.remoteUDP == nil || udpAddrEqual(cur.remoteUDP, addr))
	needUpgrade := shouldUpgradeExistingConn(cur, addr, usesAux)
	d.connMu.Unlock()

	if rtt > 0 {
		ms := rtt.Milliseconds()
		if ms == 0 {
			ms = 1
		}
		now := time.Now()
		d.stateMu.Lock()
		meta, ok := d.peerMeta[peerID]
		if !ok {
			meta = &peerRuntimeMeta{linkType: proto.LinkDisconnected}
			d.peerMeta[peerID] = meta
		}
		if !curLive || matchesActiveDirect || meta.rttMillis == 0 {
			meta.rttMillis = ms
			meta.rttUpdatedAt = now
		}
		d.stateMu.Unlock()
	}

	if needUpgrade {
		go d.tryUpgradeToDirect(d.ctx, peerID, addr)
	}
}

func (d *Daemon) tryUpgradeToDirect(ctx context.Context, peerID string, addr *net.UDPAddr) {
	if addr == nil {
		return
	}
	if ctx == nil {
		ctx = d.ctx
	}
	targetAddr := canonicalizeUDPAddr(addr)
	for {
		targetUsesAux := false
		if d.magicsock != nil {
			if curBest, _, _, usesAux, ok := d.magicsock.VerifiedUDPPath(peerID, directPathFreshDuration); ok && udpAddrEqual(curBest, targetAddr) {
				targetUsesAux = usesAux
			}
		}

		d.connMu.Lock()
		cur := d.activeConns[peerID]
		if !shouldUpgradeExistingConn(cur, targetAddr, targetUsesAux) {
			d.connMu.Unlock()
			return
		}
		flight, inFlight := d.upgradingPeers[peerID]
		if !inFlight {
			flight = &directUpgradeFlight{
				addr: targetAddr,
				done: make(chan struct{}),
			}
			d.upgradingPeers[peerID] = flight
			go d.runDirectUpgrade(peerID, targetAddr, flight)
		}
		d.connMu.Unlock()

		select {
		case <-flight.done:
		case <-ctx.Done():
			return
		case <-d.ctx.Done():
			return
		}

		if !inFlight {
			// Check once whether MagicSock learned an even better path while our dial was in-flight.
			if d.magicsock != nil {
				if newerAddr, _, _, newerAux, ok := d.magicsock.VerifiedUDPPath(peerID, directPathFreshDuration); ok && !udpAddrEqual(newerAddr, targetAddr) {
					d.connMu.Lock()
					needFollowup := shouldUpgradeExistingConn(d.activeConns[peerID], newerAddr, newerAux)
					d.connMu.Unlock()
					if needFollowup {
						targetAddr = canonicalizeUDPAddr(newerAddr)
						continue
					}
				}
			}
			return
		}
		// Another upgrade was in-flight; if it already attempted this exact addr, don't retry it.
		if udpAddrEqual(flight.addr, targetAddr) {
			return
		}
	}
}

func (d *Daemon) runDirectUpgrade(peerID string, addr *net.UDPAddr, flight *directUpgradeFlight) {
	defer func() {
		d.connMu.Lock()
		if d.upgradingPeers[peerID] == flight {
			delete(d.upgradingPeers, peerID)
		}
		close(flight.done)
		d.connMu.Unlock()
	}()

	d.stateMu.RLock()
	peer, ok := d.peers[peerID]
	conflict := d.peerKeyConflict[peerID]
	d.stateMu.RUnlock()
	if !ok || conflict || peer.PendingApproval {
		return
	}
	expectedPub, okPub := d.lookupPeerPublicKey(peerID)
	if !okPub {
		var err error
		expectedPub, err = DecodeEd25519PublicKey(peer.PublicKey)
		if err != nil {
			return
		}
	}

	upCtx, cancel := context.WithTimeout(d.ctx, bgDirectUpgradeTimeout)
	directConn, retainedAux, remoteUDP, err := d.dialQUICWithAux(upCtx, peerID, addr, expectedPub)
	cancel()
	if err != nil {
		if d.ctx.Err() == nil {
			if curAddr, _, ok := d.magicsock.VerifiedUDPAddr(peerID, directPathFreshDuration); ok && udpAddrEqual(curAddr, addr) {
				d.magicsock.InvalidatePeerDirect(peerID)
			}
		}
		return
	}
	if d.ctx.Err() != nil {
		_ = directConn.CloseWithError(0, "daemon closed")
		if retainedAux != nil && d.magicsock != nil {
			d.magicsock.ReleaseAux(retainedAux)
		}
		return
	}
	_, rtt, _ := d.magicsock.VerifiedUDPAddr(peerID, directPathFreshDuration)
	d.installActiveConn(peerID, directConn, proto.LinkDirect, remoteUDP.String(), remoteUDP, retainedAux, rtt)
}

func (d *Daemon) triggerHolePunchForUpgrade(peer proto.NodeInfo) {
	d.stateMu.Lock()
	meta, ok := d.peerMeta[peer.ID]
	if !ok {
		meta = &peerRuntimeMeta{linkType: proto.LinkDisconnected}
		d.peerMeta[peer.ID] = meta
	}
	throttled := time.Since(meta.lastPunch) < 1500*time.Millisecond
	if !throttled {
		meta.lastPunch = time.Now()
	}
	selfNAT := d.selfNAT
	selfID := d.identity.NodeID
	d.stateMu.Unlock()

	if !throttled {
		_ = d.sendSignalEnvelope(proto.SignalEnvelope{
			Type:       "punch_request",
			FromNodeID: selfID,
			ToNodeID:   peer.ID,
			Timestamp:  time.Now().Unix(),
		})
	}
	// Always ensure local UDP SMDC probes fire toward current candidates when an interactive
	// stream is actively waiting to upgrade off LinkRelay.
	d.magicsock.StartPunch(d.ctx, selfNAT, peer)
}

func (d *Daemon) triggerHolePunch(peer proto.NodeInfo) {
	d.stateMu.Lock()
	meta, ok := d.peerMeta[peer.ID]
	if !ok {
		meta = &peerRuntimeMeta{linkType: proto.LinkDisconnected}
		d.peerMeta[peer.ID] = meta
	}
	if time.Since(meta.lastPunch) < 1500*time.Millisecond {
		d.stateMu.Unlock()
		return
	}
	meta.lastPunch = time.Now()
	selfNAT := d.selfNAT
	selfID := d.identity.NodeID
	d.stateMu.Unlock()

	_ = d.sendSignalEnvelope(proto.SignalEnvelope{
		Type:       "punch_request",
		FromNodeID: selfID,
		ToNodeID:   peer.ID,
		Timestamp:  time.Now().Unix(),
	})
	d.magicsock.StartPunch(d.ctx, selfNAT, peer)
}

// prewarmPeerDirectPaths proactively probes direct LAN / IPv6 / Cone-NAT UDP candidates in background
// when online approved peers are learned, so VerifiedUDPAddr is already warm (0ms) before SSH/PTY connects.
func (d *Daemon) prewarmPeerDirectPaths(candidates []proto.NodeInfo) {
	if d.magicsock == nil || len(candidates) == 0 {
		return
	}
	select {
	case <-d.ctx.Done():
		return
	default:
	}

	var toProbe []proto.NodeInfo
	var selfNAT proto.NATType

	d.stateMu.Lock()
	selfID := d.identity.NodeID
	selfNAT = d.selfNAT
	for _, p := range candidates {
		if len(toProbe) >= 8 {
			break
		}
		if p.ID == "" || p.ID == selfID || !p.Online || p.PendingApproval || p.PublicKey == "" || len(p.Endpoints) == 0 {
			continue
		}
		if d.peerKeyConflict[p.ID] {
			continue
		}
		if _, _, ok := d.magicsock.VerifiedUDPAddr(p.ID, directPathFreshDuration); ok {
			continue
		}
		meta, ok := d.peerMeta[p.ID]
		if !ok {
			meta = &peerRuntimeMeta{linkType: proto.LinkDisconnected}
			d.peerMeta[p.ID] = meta
		}
		// Keep background pre-warming sparse (at least 15s apart) and do NOT block an immediate
		// explicit triggerHolePunch (which checks lastPunch < 1.5s) by leaving lastPunch untouched here
		// unless we haven't prewarmed recently: use a 2s backdate so explicit connects still send punch_request!
		if !meta.lastPunch.IsZero() && time.Since(meta.lastPunch) < 15*time.Second {
			continue
		}
		meta.lastPunch = time.Now().Add(-2 * time.Second)
		toProbe = append(toProbe, p)
	}
	d.stateMu.Unlock()

	for _, peer := range toProbe {
		d.magicsock.StartPunch(d.ctx, selfNAT, peer)
	}
}

func (d *Daemon) updatePeerLinkMeta(peerID string, link proto.LinkType, remoteAddr string, rttMillis int64, lastErr string) {
	var updatedAt time.Time
	if rttMillis > 0 {
		updatedAt = time.Now()
	}
	d.updatePeerLinkMetaAt(peerID, link, remoteAddr, rttMillis, updatedAt, lastErr)
}

func (d *Daemon) updatePeerLinkMetaAt(peerID string, link proto.LinkType, remoteAddr string, rttMillis int64, rttUpdatedAt time.Time, lastErr string) {
	d.stateMu.Lock()
	defer d.stateMu.Unlock()
	meta, ok := d.peerMeta[peerID]
	if !ok {
		meta = &peerRuntimeMeta{}
		d.peerMeta[peerID] = meta
	}
	if link != "" {
		meta.linkType = link
	}
	if remoteAddr != "" {
		meta.remoteAddr = remoteAddr
	}
	if rttMillis >= 0 {
		meta.rttMillis = rttMillis
		if !rttUpdatedAt.IsZero() && (meta.rttUpdatedAt.IsZero() || rttUpdatedAt.After(meta.rttUpdatedAt)) {
			meta.rttUpdatedAt = rttUpdatedAt
		}
	}
	meta.lastError = lastErr
}

// ActivePeerLink returns the active LinkType for peerID (inspecting live QUIC connections first).
func (d *Daemon) ActivePeerLink(peerID string) (proto.LinkType, string) {
	d.connMu.Lock()
	if entry, ok := d.activeConns[peerID]; ok && entry.conn.Context().Err() == nil && !entry.draining.Load() {
		lt, ra := entry.linkType, entry.remoteAddr
		d.connMu.Unlock()
		return lt, ra
	}
	d.connMu.Unlock()

	d.stateMu.RLock()
	defer d.stateMu.RUnlock()
	if meta, ok := d.peerMeta[peerID]; ok && meta.linkType != "" {
		return meta.linkType, meta.remoteAddr
	}
	return proto.LinkDisconnected, ""
}

const defaultCachedPingMaxAge = 15 * time.Second

// PingPeer opens a PING_DIAG stream over QUIC to measure end-to-end RTT and active LinkType.
func (d *Daemon) PingPeer(ctx context.Context, peerID string) (proto.PeerRuntimeStatus, error) {
	return d.PingPeerWithOptions(ctx, peerID, false, 0)
}

// PingPeerWithOptions measures peer RTT and LinkType. When preferCached is true and a live
// connection already has a fresh RTT sample (from Disco keepalives or a recent probe within
// maxAge, defaulting to 15s), it returns the cached status without opening a PING_DIAG stream.
func (d *Daemon) PingPeerWithOptions(ctx context.Context, peerID string, preferCached bool, maxAge time.Duration) (proto.PeerRuntimeStatus, error) {
	peerID = strings.TrimSpace(peerID)
	if preferCached {
		if peerID != "" && peerID == d.SelfNodeID() {
			return d.GetPeerStatus(peerID), errors.New(errSelfPeerTunnel)
		}
		if maxAge <= 0 {
			maxAge = defaultCachedPingMaxAge
		}
		d.stateMu.RLock()
		peer, ok := d.peers[peerID]
		conflict := d.peerKeyConflict[peerID]
		var metaRTT int64
		var metaUpdatedAt time.Time
		if meta, hasMeta := d.peerMeta[peerID]; hasMeta {
			metaRTT = meta.rttMillis
			metaUpdatedAt = meta.rttUpdatedAt
		}
		d.stateMu.RUnlock()
		if !ok {
			return d.GetPeerStatus(peerID), fmt.Errorf("unknown peer %q", peerID)
		}
		if conflict {
			return d.GetPeerStatus(peerID), errors.New("安全拦截：检测到对端节点 Ed25519 公钥指纹异常变更（疑似中间人篡改），已阻断连接")
		}
		if peer.PendingApproval {
			return d.GetPeerStatus(peerID), errors.New("该设备正在等待机主审批放行，暂不可建立数据连接")
		}

		d.connMu.Lock()
		cur := d.activeConns[peerID]
		curLive := cur != nil && cur.conn.Context().Err() == nil && !cur.draining.Load()
		var curLink proto.LinkType
		var curRemoteUDP *net.UDPAddr
		var curRemoteAddr string
		if curLive {
			curLink = cur.linkType
			curRemoteUDP = cur.remoteUDP
			curRemoteAddr = cur.remoteAddr
		}
		d.connMu.Unlock()

		if curLive {
			if curLink == proto.LinkDirect && d.magicsock != nil {
				if addr, udpRTT, lastPong, _, hasUDP := d.magicsock.VerifiedUDPPath(peerID, maxAge); hasUDP && udpRTT > 0 && !lastPong.IsZero() && (curRemoteUDP == nil || udpAddrEqual(addr, curRemoteUDP)) {
					ms := udpRTT.Milliseconds()
					if ms == 0 {
						ms = 1
					}
					d.updatePeerLinkMetaAt(peerID, curLink, curRemoteAddr, ms, lastPong, "")
					return d.GetPeerStatus(peerID), nil
				}
			}
			if metaRTT > 0 && !metaUpdatedAt.IsZero() && time.Since(metaUpdatedAt) <= maxAge {
				return d.GetPeerStatus(peerID), nil
			}
		}
	}

	t0 := time.Now()
	stream, resp, err := d.OpenPeerStream(ctx, peerID, proto.StreamOpenRequest{
		Kind:       proto.StreamPingDiag,
		ClientTime: t0.UnixNano(),
	})
	if err != nil {
		return d.GetPeerStatus(peerID), err
	}
	_ = stream.Close()

	rtt := time.Since(t0).Milliseconds()
	if rtt == 0 {
		rtt = 1
	}
	lt, ra := d.ActivePeerLink(peerID)
	if lt == proto.LinkDisconnected && resp.LinkType != "" {
		lt = resp.LinkType
	}
	d.updatePeerLinkMeta(peerID, lt, ra, rtt, "")
	return d.GetPeerStatus(peerID), nil
}

func (d *Daemon) GetPeerStatus(peerID string) proto.PeerRuntimeStatus {
	lt, ra := d.ActivePeerLink(peerID)
	var udpAddr *net.UDPAddr
	var udpRTT time.Duration
	var udpPongAt time.Time
	var hasUDP bool
	if d.magicsock != nil {
		udpAddr, udpRTT, udpPongAt, _, hasUDP = d.magicsock.VerifiedUDPPath(peerID, directPathFreshDuration)
	}

	d.stateMu.RLock()
	node := d.peers[peerID]
	conflict := d.peerKeyConflict[peerID]
	var rtt int64
	var rttUpdatedAt time.Time
	var lastErr string
	if meta, ok := d.peerMeta[peerID]; ok {
		rtt = meta.rttMillis
		rttUpdatedAt = meta.rttUpdatedAt
		lastErr = meta.lastError
		if ra == "" {
			ra = meta.remoteAddr
		}
	}
	d.stateMu.RUnlock()

	if hasUDP && udpRTT > 0 && !udpPongAt.IsZero() {
		matchesLink := lt == proto.LinkDisconnected ||
			(lt == proto.LinkDirect && (ra == "" || udpAddr == nil || ra == udpAddr.String()))
		if matchesLink && (rtt <= 0 || udpPongAt.After(rttUpdatedAt)) {
			ms := udpRTT.Milliseconds()
			if ms == 0 {
				ms = 1
			}
			rtt = ms
			rttUpdatedAt = udpPongAt
		}
	}
	if conflict && lastErr == "" {
		lastErr = "检测到节点公钥指纹变更，已锁定阻断"
	}
	var rttUpdatedAtMs int64
	if !rttUpdatedAt.IsZero() {
		rttUpdatedAtMs = rttUpdatedAt.UnixMilli()
	}
	return proto.PeerRuntimeStatus{
		Node:         node,
		LinkType:     lt,
		RTTMillis:    rtt,
		RTTUpdatedAt: rttUpdatedAtMs,
		RemoteAddr:   ra,
		LastError:    lastErr,
		KeyConflict:  conflict,
	}
}

func (d *Daemon) BuildStatus() proto.DaemonStatus {
	d.stateMu.RLock()
	selfID := d.identity.NodeID
	selfPub := d.identity.PublicKey
	selfPol := cloneSelfPolicy(d.identity.SelfPolicy)
	selfNAT := d.selfNAT
	netPrefs := d.netPrefs
	loggedIn := d.session.LoggedIn
	serverURL := d.session.ServerURL
	var userCopy *proto.UserInfo
	if d.session.User != nil {
		u := *d.session.User
		userCopy = &u
	}
	peerIDs := make([]string, 0, len(d.peers))
	for pid := range d.peers {
		peerIDs = append(peerIDs, pid)
	}
	myShares := append([]proto.ShareCodeInfo{}, d.myShares...)
	recGrants := append([]proto.ShareGrantInfo{}, d.receivedGrants...)
	homeRelayID := d.homeRelayID
	relayRegions := append([]proto.RelayRegion(nil), d.relayRegions...)
	d.stateMu.RUnlock()

	if homeRelayID == "" && d.magicsock != nil {
		homeRelayID = d.magicsock.HomeRelayID()
	}

	sort.Strings(peerIDs)
	peerStatuses := make([]proto.PeerRuntimeStatus, 0, len(peerIDs))
	for _, pid := range peerIDs {
		peerStatuses = append(peerStatuses, d.GetPeerStatus(pid))
	}

	portMapStatus := "disabled"
	if d.portMapper != nil {
		portMapStatus = d.portMapper.StatusString()
	}
	udpRelayActive := d.magicsock != nil && d.magicsock.IsUDPRelayActive()

	return proto.DaemonStatus{
		Running:         true,
		Hibernated:      d.hibernated.Load(),
		Version:         DaemonVersion,
		PID:             os.Getpid(),
		LoggedIn:        loggedIn,
		ServerURL:       serverURL,
		SignalConnected: d.signalConnected.Load(),
		SelfNodeID:      selfID,
		SelfPublicKey:   selfPub,
		SelfNATType:     selfNAT,
		SelfPolicy:      selfPol,
		NetPrefs:        netPrefs,
		PortMapStatus:   portMapStatus,
		UDPRelayActive:  udpRelayActive,
		HomeRelayID:     homeRelayID,
		RelayRegions:    relayRegions,
		LocalForwards:   d.ListLocalForwards(""),
		User:            userCopy,
		Peers:           peerStatuses,
		MyShares:        myShares,
		ReceivedGrants:  recGrants,
	}
}

// ============================================================================
// Server REST Integration & WSS Signaling (/ws/signal)
// ============================================================================

func isAllowedCleartextHost(host string) bool {
	h := strings.ToLower(strings.Trim(strings.TrimSpace(host), "[]"))
	return h == "localhost" || h == "127.0.0.1" || h == "::1" || strings.HasSuffix(h, ".localhost") || strings.HasSuffix(h, ".local")
}

func normalizeServerURL(raw string) (string, error) {
	raw = strings.TrimSpace(raw)
	if raw == "" {
		return "", errors.New("serverUrl is required")
	}
	if !strings.Contains(raw, "://") {
		raw = "https://" + raw
	}
	u, err := url.Parse(raw)
	if err != nil || u.Host == "" {
		return "", fmt.Errorf("invalid serverUrl %q", raw)
	}
	scheme := strings.ToLower(u.Scheme)
	if scheme != "https" && scheme != "http" {
		return "", fmt.Errorf("unsupported serverUrl scheme %q", u.Scheme)
	}
	if scheme == "http" && !isAllowedCleartextHost(u.Hostname()) {
		return "", errors.New("安全拦截：公网协调服务器必须使用 https:// 加密协议（仅本机调试允许 http://127.0.0.1）")
	}
	u.Path = strings.TrimRight(u.Path, "/")
	u.RawQuery = ""
	u.Fragment = ""
	return u.String(), nil
}

func defaultSTUNAddrsForServer(serverURL string, override1, override2 string) (string, string) {
	s1 := strings.TrimSpace(override1)
	s2 := strings.TrimSpace(override2)
	if s1 != "" && s2 != "" {
		return s1, s2
	}
	u, err := url.Parse(serverURL)
	if err != nil || u.Hostname() == "" {
		return s1, s2
	}
	host := u.Hostname()
	if s1 == "" {
		s1 = net.JoinHostPort(host, "3478")
	}
	if s2 == "" {
		s2 = net.JoinHostPort(host, "3479")
	}
	return s1, s2
}

func isLoopbackServerURL(serverURL string) bool {
	u, err := url.Parse(strings.TrimSpace(serverURL))
	if err != nil || u.Hostname() == "" {
		return false
	}
	h := strings.ToLower(strings.Trim(u.Hostname(), "[]"))
	if h == "localhost" {
		return true
	}
	if ip, perr := netip.ParseAddr(h); perr == nil {
		return ip.IsLoopback()
	}
	return false
}

func (d *Daemon) GetNetPreferences() proto.NetPreferences {
	d.stateMu.RLock()
	defer d.stateMu.RUnlock()
	out := d.netPrefs
	if len(d.netPrefs.PublicSTUNServers) > 0 {
		out.PublicSTUNServers = append([]string(nil), d.netPrefs.PublicSTUNServers...)
	}
	return out
}

func (d *Daemon) isBypassTUNEnabled() bool {
	d.stateMu.RLock()
	enabled := d.netPrefs.BypassTUN
	d.stateMu.RUnlock()
	return enabled
}

func (d *Daemon) dialServerContext(ctx context.Context, network, addr string) (net.Conn, error) {
	c, _, err := bypass.Dial(ctx, network, addr, bypass.DialOptions{Bypass: d.isBypassTUNEnabled(), Interactive: true})
	return c, err
}

func (d *Daemon) UpdateNetPreferences(ctx context.Context, prefs proto.NetPreferences) (proto.DaemonStatus, error) {
	d.stateMu.Lock()
	prevBypass := d.netPrefs.BypassTUN
	d.netPrefs = prefs
	serverURL := d.session.ServerURL
	loggedIn := d.session.LoggedIn && serverURL != ""
	d.stateMu.Unlock()

	if err := saveNetPreferences(d.cfg.StateDir, prefs); err != nil {
		return d.BuildStatus(), err
	}
	if prevBypass != prefs.BypassTUN {
		bypass.InvalidateCache()
		if d.httpTransport != nil {
			d.httpTransport.CloseIdleConnections()
		}
		if d.magicsock != nil {
			d.magicsock.SetBypassTUN(prefs.BypassTUN && serverURL != "" && !isLoopbackServerURL(serverURL))
		}
		if loggedIn {
			// Reconnect signal and relay sockets cleanly under the new routing preference without touching peer shells.
			d.stopSignalLoop()
			d.ensureSignalLoop()
			if d.magicsock != nil {
				go func() {
					d.magicsock.ForceReconnectRelay()
					d.magicsock.sendUDPRelayRegister()
				}()
			}
		}
	}
	if d.portMapper != nil {
		d.portMapper.SetEnabled(prefs.EnablePortMap)
		if prefs.EnablePortMap && !isLoopbackServerURL(serverURL) {
			go func() {
				pCtx, cancel := context.WithTimeout(d.ctx, 2*time.Second)
				_, _ = d.portMapper.ProbeAndMap(pCtx)
				cancel()
				d.refreshNATProbeAndBroadcast(d.ctx)
			}()
		} else {
			go d.refreshNATProbeAndBroadcast(d.ctx)
		}
	}
	return d.BuildStatus(), nil
}

// UpgradePeerToDirect actively triggers NAT refresh + hole punch + direct QUIC upgrade for a peer.
func (d *Daemon) UpgradePeerToDirect(ctx context.Context, peerID string) (proto.PeerRuntimeStatus, error) {
	peerID = strings.TrimSpace(peerID)
	if peerID != "" && peerID == d.SelfNodeID() {
		return d.GetPeerStatus(peerID), errors.New(errSelfPeerTunnel)
	}
	d.stateMu.RLock()
	peer, ok := d.peers[peerID]
	d.stateMu.RUnlock()
	if !ok {
		return d.GetPeerStatus(peerID), fmt.Errorf("unknown peer %q", peerID)
	}
	d.triggerHolePunchForUpgrade(peer)
	waitCtx, cancel := context.WithTimeout(ctx, 2500*time.Millisecond)
	addr, err := d.magicsock.WaitDirectAddr(waitCtx, peerID)
	cancel()
	if err == nil && addr != nil {
		upCtx, cancelUp := context.WithTimeout(ctx, syncDirectUpgradeTimeout)
		d.tryUpgradeToDirect(upCtx, peerID, addr)
		cancelUp()
	}
	return d.GetPeerStatus(peerID), nil
}

// HandleNetworkChanged re-probes UPnP/STUN/local interfaces, sends updated hello, wakes relay,
// and re-punches active/relay peers after Wi-Fi/VPN/sleep transitions.
func (d *Daemon) HandleNetworkChanged(ctx context.Context) {
	d.networkChangeGen.Add(1)
	if d.IsHibernated() {
		return
	}
	bypass.InvalidateCache()
	d.notifySSHLifecycle(conn.EnvNetworkChanged)
	if d.httpTransport != nil {
		d.httpTransport.CloseIdleConnections()
	}
	if d.lanDiscoverer != nil {
		d.lanDiscoverer.RefreshInterfaces()
		go d.lanDiscoverer.TriggerProbe()
	}

	d.stateMu.RLock()
	serverURL := d.session.ServerURL
	loggedIn := d.session.LoggedIn && serverURL != ""
	prefs := d.netPrefs
	d.stateMu.RUnlock()

	if d.magicsock != nil {
		d.magicsock.ResetBypassSuppressionIfRouteChanged()
		d.magicsock.SetBypassTUN(prefs.BypassTUN && serverURL != "" && !isLoopbackServerURL(serverURL))
	}

	if d.portMapper != nil && prefs.EnablePortMap && !isLoopbackServerURL(serverURL) {
		pCtx, cancel := context.WithTimeout(ctx, 1800*time.Millisecond)
		_, _ = d.portMapper.ProbeAndMap(pCtx)
		cancel()
	}
	d.refreshNATProbeAndBroadcast(ctx)
	if loggedIn {
		d.magicsock.WakeRelay()
		d.magicsock.sendUDPRelayRegister()
	}

	// Re-punch all peers that have active connections (especially Relay connections)
	var toRepunch []proto.NodeInfo
	d.connMu.Lock()
	activeIDs := make([]string, 0, len(d.activeConns))
	for pid, entry := range d.activeConns {
		if entry != nil && entry.conn.Context().Err() == nil && !entry.draining.Load() {
			activeIDs = append(activeIDs, pid)
		}
	}
	d.connMu.Unlock()

	d.stateMu.RLock()
	for _, pid := range activeIDs {
		if p, ok := d.peers[pid]; ok && p.Online {
			toRepunch = append(toRepunch, p)
		}
	}
	d.stateMu.RUnlock()

	for _, p := range toRepunch {
		d.triggerHolePunchForUpgrade(p)
	}
}

func endpointsEqual(a, b []proto.CandidateEndpoint) bool {
	if len(a) != len(b) {
		return false
	}
	for i := range a {
		if a[i] != b[i] {
			return false
		}
	}
	return true
}

func (d *Daemon) refreshNATProbeAndBroadcast(ctx context.Context) {
	d.stateMu.RLock()
	prevNAT := d.selfNAT
	prevEPs := append([]proto.CandidateEndpoint(nil), d.selfEndpoints...)
	serverURL := d.session.ServerURL
	selfID := d.identity.NodeID
	d.stateMu.RUnlock()

	nat, cands, subnets := d.refreshNATProbe(ctx, serverURL)
	if d.signalConnected.Load() && (nat != prevNAT || !endpointsEqual(prevEPs, cands)) {
		_ = d.sendSignalEnvelope(proto.SignalEnvelope{
			Type:       "hello",
			FromNodeID: selfID,
			NATType:    nat,
			Endpoints:  cands,
			LANSubnets: subnets,
			Timestamp:  time.Now().Unix(),
		})
	}
}

func relayRecoveryInterval(attempt int) time.Duration {
	switch {
	case attempt <= 0:
		return 5 * time.Second
	case attempt == 1:
		return 10 * time.Second
	case attempt == 2:
		return 20 * time.Second
	default:
		return 30 * time.Second
	}
}

// runRelayRecoveryLoop periodically attempts to upgrade any active LinkRelay peer to LinkDirect,
// using fast-then-steady per-peer backoff (5s -> 10s -> 20s -> 30s) that resets automatically on
// Direct upgrade, disconnect, or network changes.
func (d *Daemon) runRelayRecoveryLoop() {
	type peerRecoveryState struct {
		attempts int
		nextAt   time.Time
	}
	backoff := make(map[string]*peerRecoveryState)
	lastNetGen := d.networkChangeGen.Load()

	ticker := time.NewTicker(5 * time.Second)
	defer ticker.Stop()
	for {
		select {
		case <-d.ctx.Done():
			return
		case <-ticker.C:
			if curGen := d.networkChangeGen.Load(); curGen != lastNetGen {
				lastNetGen = curGen
				clear(backoff)
			}
			if !d.signalConnected.Load() {
				continue
			}
			var relayPeerIDs []string
			activeRelaySet := make(map[string]struct{})
			d.connMu.Lock()
			for pid, entry := range d.activeConns {
				if entry != nil && entry.linkType == proto.LinkRelay && entry.conn.Context().Err() == nil && !entry.draining.Load() {
					relayPeerIDs = append(relayPeerIDs, pid)
					activeRelaySet[pid] = struct{}{}
				}
			}
			d.connMu.Unlock()
			for pid := range backoff {
				if _, stillRelayed := activeRelaySet[pid]; !stillRelayed {
					delete(backoff, pid)
				}
			}
			if len(relayPeerIDs) == 0 {
				continue
			}
			now := time.Now()
			for _, pid := range relayPeerIDs {
				if addr, _, ok := d.magicsock.VerifiedUDPAddr(pid, directPathFreshDuration); ok {
					go d.tryUpgradeToDirect(d.ctx, pid, addr)
					continue
				}
				st, ok := backoff[pid]
				if !ok {
					st = &peerRecoveryState{nextAt: now}
					backoff[pid] = st
				}
				if now.Before(st.nextAt) {
					continue
				}
				d.stateMu.RLock()
				peer, exists := d.peers[pid]
				d.stateMu.RUnlock()
				if exists && peer.Online && !peer.PendingApproval {
					d.triggerHolePunch(peer)
					st.nextAt = now.Add(relayRecoveryInterval(st.attempts))
					st.attempts++
				}
			}
		}
	}
}

// runNATKeepaliveLoop maintains UPnP/NAT-PMP/PCP leases and periodically re-probes STUN to prevent
// NAT mapping expiry and detect public IP/port drift automatically.
func (d *Daemon) runNATKeepaliveLoop() {
	// Initial async router port-mapping probe shortly after daemon startup
	initTimer := time.NewTimer(150 * time.Millisecond)
	select {
	case <-d.ctx.Done():
		initTimer.Stop()
		return
	case <-initTimer.C:
	}

	d.stateMu.RLock()
	initServerURL := d.session.ServerURL
	initPrefs := d.netPrefs
	d.stateMu.RUnlock()
	if d.portMapper != nil && initPrefs.EnablePortMap && !isLoopbackServerURL(initServerURL) {
		pCtx, cancel := context.WithTimeout(d.ctx, 1800*time.Millisecond)
		if _, err := d.portMapper.ProbeAndMap(pCtx); err == nil {
			cancel()
			d.refreshNATProbeAndBroadcast(d.ctx)
		} else {
			cancel()
		}
	}

	stunTicker := time.NewTicker(45 * time.Second)
	defer stunTicker.Stop()
	pmTicker := time.NewTicker(portMapRenewInterval)
	defer pmTicker.Stop()
	grantTicker := time.NewTicker(15 * time.Minute)
	defer grantTicker.Stop()

	for {
		select {
		case <-d.ctx.Done():
			return
		case <-grantTicker.C:
			if !d.signalConnected.Load() {
				continue
			}
			if d.hasSharedPeerTicketNeedingRefresh(time.Now(), proto.GrantTicketRefreshLeadTime) {
				rCtx, cancel := context.WithTimeout(d.ctx, 10*time.Second)
				_ = d.refreshDirectoryFromServer(rCtx)
				cancel()
			}
		case <-pmTicker.C:
			d.stateMu.RLock()
			srvURL := d.session.ServerURL
			prefs := d.netPrefs
			d.stateMu.RUnlock()
			if d.portMapper != nil && prefs.EnablePortMap && !isLoopbackServerURL(srvURL) {
				pCtx, cancel := context.WithTimeout(d.ctx, 2*time.Second)
				_, _ = d.portMapper.ProbeAndMap(pCtx)
				cancel()
				d.refreshNATProbeAndBroadcast(d.ctx)
			}
		case <-stunTicker.C:
			if !d.signalConnected.Load() {
				continue
			}
			d.stateMu.RLock()
			srvURL := d.session.ServerURL
			d.stateMu.RUnlock()
			if isLoopbackServerURL(srvURL) {
				continue
			}
			d.refreshNATProbeAndBroadcast(d.ctx)
		}
	}
}

func (d *Daemon) refreshNATProbe(ctx context.Context, serverURL string) (proto.NATType, []proto.CandidateEndpoint, []string) {
	s1, s2 := defaultSTUNAddrsForServer(serverURL, d.cfg.STUNAddr1, d.cfg.STUNAddr2)
	prefs := d.GetNetPreferences()
	opts := NATProbeOptions{
		EnablePublicSTUN:  prefs.EnablePublicSTUN && !isLoopbackServerURL(serverURL),
		PublicSTUNServers: prefs.PublicSTUNServers,
	}
	if d.portMapper != nil && prefs.EnablePortMap {
		if m, ok := d.portMapper.CurrentMapping(); ok {
			opts.MappedEndpoint = m.ExternalAddr
			opts.MappedIsGlobal = m.IsGlobalIP
			opts.MappedProtocol = m.Protocol
		}
	}

	if d.magicsock == nil {
		d.stateMu.RLock()
		nat := d.selfNAT
		cands := append([]proto.CandidateEndpoint(nil), d.selfEndpoints...)
		subnets := append([]string(nil), d.selfLANSubnets...)
		d.stateMu.RUnlock()
		return nat, cands, subnets
	}

	probeCtx, cancel := context.WithTimeout(ctx, 2500*time.Millisecond)
	nat, cands, subnets := d.magicsock.ProbeNATWithOptions(probeCtx, s1, s2, opts)
	cancel()

	d.stateMu.Lock()
	d.selfNAT = nat
	d.selfEndpoints = cands
	d.selfLANSubnets = subnets
	d.stateMu.Unlock()
	return nat, cands, subnets
}

var passwordNewlineReplacer = strings.NewReplacer("\r", "", "\n", "")

// ServerAPIError represents a structured HTTP error response returned by the coordination server.
type ServerAPIError struct {
	StatusCode   int
	Message      string
	TOTPRequired bool
}

func (e *ServerAPIError) Error() string {
	if e == nil {
		return ""
	}
	return e.Message
}

func (d *Daemon) authenticate(ctx context.Context, isRegister bool, serverURL, username, password, totpCode, deviceName string) (proto.DaemonStatus, error) {
	normURL, err := normalizeServerURL(serverURL)
	if err != nil {
		return d.BuildStatus(), err
	}
	password = passwordNewlineReplacer.Replace(password)
	endpoint := "/api/v1/auth/login"
	if isRegister {
		endpoint = "/api/v1/auth/register"
	}

	var authResp proto.AuthResponse
	if err := d.doServerJSON(ctx, normURL, "", http.MethodPost, endpoint, proto.AuthRequest{
		Username: strings.TrimSpace(username),
		Password: password,
		TOTPCode: strings.TrimSpace(totpCode),
	}, &authResp); err != nil {
		return d.BuildStatus(), err
	}

	var srvPub ed25519.PublicKey
	if authResp.ServerPublicKey != "" {
		srvPub, _ = DecodeEd25519PublicKey(authResp.ServerPublicKey)
	}

	d.stateMu.Lock()
	u := authResp.User
	d.session = &persistedSession{
		LoggedIn:        true,
		ServerURL:       normURL,
		AccessToken:     authResp.AccessToken,
		RefreshToken:    authResp.RefreshToken,
		ExpiresAt:       authResp.ExpiresAt,
		ServerPublicKey: authResp.ServerPublicKey,
		DeviceName:      strings.TrimSpace(deviceName),
		User:            &u,
	}
	d.serverPubKey = srvPub
	bypassMeshTUN := d.netPrefs.BypassTUN && !isLoopbackServerURL(normURL)
	sessCopy := *d.session
	d.stateMu.Unlock()

	if d.magicsock != nil {
		d.magicsock.SetBypassTUN(bypassMeshTUN)
	}

	if err := saveSession(d.cfg.StateDir, &sessCopy); err != nil {
		return d.BuildStatus(), err
	}

	if err := d.syncWithServer(ctx); err != nil {
		return d.BuildStatus(), err
	}
	d.ensureSignalLoop()
	return d.BuildStatus(), nil
}

func (d *Daemon) Logout() (proto.DaemonStatus, error) {
	d.stateMu.RLock()
	prevServer := d.session.ServerURL
	prevRefresh := d.session.RefreshToken
	d.stateMu.RUnlock()

	if prevServer != "" && prevRefresh != "" {
		logoutCtx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
		_ = d.doServerJSON(logoutCtx, prevServer, "", http.MethodPost, "/api/v1/auth/logout", map[string]string{
			"refreshToken": prevRefresh,
		}, nil)
		cancel()
	}

	d.stopSignalLoop()
	if d.forwardManager != nil {
		d.forwardManager.CloseAll()
	}
	if d.magicsock != nil {
		d.magicsock.DisconnectRelay()
		d.magicsock.SetBypassTUN(false)
	}

	d.connMu.Lock()
	closingConns := d.activeConns
	d.activeConns = make(map[string]*peerConnEntry)
	d.connMu.Unlock()
	for _, entry := range closingConns {
		entry.closeGracefully()
	}

	d.stateMu.Lock()
	d.session = &persistedSession{}
	d.serverPubKey = nil
	d.peers = make(map[string]proto.NodeInfo)
	d.punchPeers = make(map[string]proto.NodeInfo)
	d.peerMeta = make(map[string]*peerRuntimeMeta)
	d.peerPubByID = make(map[string]ed25519.PublicKey)
	d.peerIDByPubKey = make(map[[ed25519.PublicKeySize]byte]string)
	d.knownPeerKeys = make(map[string]string)
	d.peerLatestKeys = make(map[string]string)
	d.peerKeyConflict = make(map[string]bool)
	d.myShares = []proto.ShareCodeInfo{}
	d.receivedGrants = []proto.ShareGrantInfo{}
	sessCopy := *d.session
	d.stateMu.Unlock()

	_ = saveKnownPeerKeys(d.cfg.StateDir, map[string]string{})
	err := saveSession(d.cfg.StateDir, &sessCopy)
	return d.BuildStatus(), err
}

func (d *Daemon) ensureFreshToken(ctx context.Context) (serverURL string, token string, err error) {
	d.stateMu.RLock()
	if !d.session.LoggedIn || d.session.ServerURL == "" || d.session.AccessToken == "" {
		d.stateMu.RUnlock()
		return "", "", errors.New("daemon is not logged in")
	}
	serverURL = d.session.ServerURL
	token = d.session.AccessToken
	refresh := d.session.RefreshToken
	exp := d.session.ExpiresAt
	d.stateMu.RUnlock()

	if exp > 0 && time.Now().Unix() > exp-45 && refresh != "" {
		var authResp proto.AuthResponse
		if rerr := d.doServerJSON(ctx, serverURL, "", http.MethodPost, "/api/v1/auth/refresh", map[string]string{
			"refreshToken": refresh,
		}, &authResp); rerr == nil && authResp.AccessToken != "" {
			d.stateMu.Lock()
			d.session.AccessToken = authResp.AccessToken
			if authResp.RefreshToken != "" {
				d.session.RefreshToken = authResp.RefreshToken
			}
			if authResp.ExpiresAt > 0 {
				d.session.ExpiresAt = authResp.ExpiresAt
			}
			if authResp.ServerPublicKey != "" {
				d.session.ServerPublicKey = authResp.ServerPublicKey
				if spk, derr := DecodeEd25519PublicKey(authResp.ServerPublicKey); derr == nil {
					d.serverPubKey = spk
				}
			}
			u := authResp.User
			if u.ID != "" {
				d.session.User = &u
			}
			sessCopy := *d.session
			token = d.session.AccessToken
			d.stateMu.Unlock()
			_ = saveSession(d.cfg.StateDir, &sessCopy)
			if d.magicsock != nil {
				d.magicsock.ConfigureRelay(serverURL, token, d.SelfNodeID())
			}
		}
	}
	return serverURL, token, nil
}

func (d *Daemon) provideRelayAuth(ctx context.Context, forceRefresh bool) (string, string, string, error) {
	if !forceRefresh {
		srvURL, tok, err := d.ensureFreshToken(ctx)
		if err != nil {
			return "", "", "", err
		}
		return srvURL, tok, d.SelfNodeID(), nil
	}
	d.stateMu.RLock()
	srvURL := d.session.ServerURL
	d.stateMu.RUnlock()
	if srvURL == "" {
		return "", "", "", errors.New("daemon is not logged in")
	}
	tok, err := d.forceRefreshToken(ctx, srvURL)
	if err != nil {
		return "", "", "", err
	}
	return srvURL, tok, d.SelfNodeID(), nil
}

func (d *Daemon) syncWithServer(ctx context.Context) error {
	serverURL, token, err := d.ensureFreshToken(ctx)
	if err != nil {
		return err
	}

	nat, cands, subnets := d.refreshNATProbe(ctx, serverURL)

	host, _ := os.Hostname()
	if host == "" {
		host = proto.BrandSlug + "-node"
	}

	d.stateMu.RLock()
	nodeID := d.identity.NodeID
	machineID := d.machineID
	pubB64 := d.identity.PublicKey
	policy := cloneSelfPolicy(d.identity.SelfPolicy)
	devName := d.session.DeviceName
	d.stateMu.RUnlock()

	if devName == "" {
		devName = host
	}
	if policy.AllowHostSSH && proto.SanitizeHostSSHUser(policy.HostSSHUser) == "" {
		policy.HostSSHUser = localSSHUsername()
	} else if !policy.AllowHostSSH {
		policy.HostSSHUser = ""
	}

	nowUnix := time.Now().Unix()
	if signedPol, serr := proto.SignNodeSelfPolicy(nodeID, policy, nowUnix, d.privKey); serr == nil {
		policy = signedPol
	}

	var registered proto.NodeInfo
	regReq := proto.RegisterNodeRequest{
		NodeID:      nodeID,
		MachineID:   machineID,
		Name:        devName,
		Hostname:    host,
		OSType:      runtime.GOOS,
		Version:     DaemonVersion,
		PublicKey:   pubB64,
		NATType:     nat,
		HomeRelayID: d.GetHomeRelayID(),
		Endpoints:   cands,
		LANSubnets:  subnets,
		Policy:      policy,
	}
	if signedReg, serr := proto.SignRegisterNodeRequest(regReq, nowUnix, d.privKey); serr == nil {
		regReq = signedReg
	}
	if _, err := d.doAuthedServerJSON(ctx, http.MethodPost, "/api/v1/nodes/register", regReq, &registered); err != nil {
		return err
	}
	if refreshedURL, refreshedTok, ferr := d.ensureFreshToken(ctx); ferr == nil {
		serverURL = refreshedURL
		token = refreshedTok
	}

	if registered.ID != "" && registered.ID != nodeID {
		newCert, cerr := BuildNodeTLSCertificate(d.privKey, registered.ID)
		d.stateMu.Lock()
		d.identity.NodeID = registered.ID
		if cerr == nil {
			d.tlsCert = newCert
		}
		idCopy := *d.identity
		d.stateMu.Unlock()
		if d.magicsock != nil {
			d.magicsock.SetSelfNodeID(registered.ID)
		}
		_ = saveIdentity(d.cfg.StateDir, &idCopy)
	}

	if d.magicsock != nil {
		d.magicsock.ConfigureRelay(serverURL, token, d.SelfNodeID())
	}

	if err := d.refreshDirectoryFromServer(ctx); err != nil {
		return err
	}
	return nil
}

func (d *Daemon) refreshDirectoryFromServer(ctx context.Context) error {
	if _, _, err := d.ensureFreshToken(ctx); err != nil {
		return err
	}

	var nodesResp struct {
		Nodes []proto.NodeInfo `json:"nodes"`
	}
	if _, err := d.doAuthedServerJSON(ctx, http.MethodGet, "/api/v1/nodes", nil, &nodesResp); err != nil {
		return err
	}

	var sharesResp struct {
		Created        []proto.ShareCodeInfo  `json:"created"`
		GrantsGiven    []proto.ShareGrantInfo `json:"grantsGiven"`
		GrantsReceived []proto.ShareGrantInfo `json:"grantsReceived"`
	}
	_, _ = d.doAuthedServerJSON(ctx, http.MethodGet, "/api/v1/shares", nil, &sharesResp)

	selfID := d.SelfNodeID()
	d.stateMu.Lock()
	present := make(map[string]bool, len(nodesResp.Nodes))
	pinnedChanged := false
	for _, n := range nodesResp.Nodes {
		if n.ID == "" || n.ID == selfID {
			continue
		}
		present[n.ID] = true
		if d.applyTOFUAndStorePeerLocked(n) {
			pinnedChanged = true
		}
	}
	var removedIDs []string
	for existingID := range d.peers {
		if !present[existingID] {
			delete(d.peers, existingID)
			delete(d.peerMeta, existingID)
			delete(d.peerLatestKeys, existingID)
			delete(d.peerKeyConflict, existingID)
			d.removePeerKeyIndexLocked(existingID)
			removedIDs = append(removedIDs, existingID)
		}
	}
	if sharesResp.Created != nil {
		d.myShares = sharesResp.Created
	} else {
		d.myShares = []proto.ShareCodeInfo{}
	}
	if sharesResp.GrantsReceived != nil {
		d.receivedGrants = sharesResp.GrantsReceived
	} else {
		d.receivedGrants = []proto.ShareGrantInfo{}
	}
	var pinnedSnap map[string]string
	if pinnedChanged {
		pinnedSnap = copyStringMap(d.knownPeerKeys)
	}
	prewarmList := make([]proto.NodeInfo, 0, len(d.peers))
	for pid, peer := range d.peers {
		if !d.peerKeyConflict[pid] {
			prewarmList = append(prewarmList, peer)
		}
	}
	d.stateMu.Unlock()
	var snapshotRevokedGrants, snapshotRevokedShares []proto.RevocationRecord
	for _, sc := range sharesResp.Created {
		if sc.NodeID == selfID && sc.RevokedAt != nil && strings.TrimSpace(sc.ID) != "" {
			expUnix := proto.RevocationExpiryUnix(*sc.RevokedAt, sc.ExpiresAt)
			snapshotRevokedShares = append(snapshotRevokedShares, proto.RevocationRecord{ID: sc.ID, ExpiresAt: expUnix})
		}
	}
	for _, g := range sharesResp.GrantsGiven {
		if g.NodeID == selfID && g.RevokedAt != nil && strings.TrimSpace(g.ID) != "" {
			expUnix := proto.RevocationExpiryUnix(*g.RevokedAt, g.ExpiresAt)
			snapshotRevokedGrants = append(snapshotRevokedGrants, proto.RevocationRecord{ID: g.ID, ExpiresAt: expUnix})
		}
	}
	if len(snapshotRevokedGrants) > 0 || len(snapshotRevokedShares) > 0 {
		d.ReconcileRevocations(snapshotRevokedGrants, snapshotRevokedShares)
	}
	for _, rid := range removedIDs {
		d.closePeerConnImmediate(rid)
	}
	if len(removedIDs) > 0 {
		d.ticketRefreshMu.Lock()
		for _, rid := range removedIDs {
			delete(d.ticketRefreshNextAt, rid)
		}
		d.ticketRefreshMu.Unlock()
	}
	if pinnedChanged {
		_ = saveKnownPeerKeys(d.cfg.StateDir, pinnedSnap)
	}
	d.prewarmPeerDirectPaths(prewarmList)
	return nil
}

func (d *Daemon) forceRefreshToken(ctx context.Context, serverURL string) (string, error) {
	d.stateMu.RLock()
	refresh := d.session.RefreshToken
	d.stateMu.RUnlock()
	if strings.TrimSpace(refresh) == "" {
		return "", errors.New("missing refresh token")
	}

	var authResp proto.AuthResponse
	if _, err := d.doServerJSONWithStatus(ctx, serverURL, "", http.MethodPost, "/api/v1/auth/refresh", map[string]string{
		"refreshToken": refresh,
	}, &authResp); err != nil {
		return "", err
	}
	if authResp.AccessToken == "" {
		return "", errors.New("empty access token in refresh response")
	}

	d.stateMu.Lock()
	d.session.AccessToken = authResp.AccessToken
	if authResp.RefreshToken != "" {
		d.session.RefreshToken = authResp.RefreshToken
	}
	if authResp.ExpiresAt > 0 {
		d.session.ExpiresAt = authResp.ExpiresAt
	}
	if authResp.ServerPublicKey != "" {
		d.session.ServerPublicKey = authResp.ServerPublicKey
		if spk, derr := DecodeEd25519PublicKey(authResp.ServerPublicKey); derr == nil {
			d.serverPubKey = spk
		}
	}
	u := authResp.User
	if u.ID != "" {
		d.session.User = &u
	}
	sessCopy := *d.session
	newToken := d.session.AccessToken
	d.stateMu.Unlock()

	_ = saveSession(d.cfg.StateDir, &sessCopy)
	if d.magicsock != nil {
		d.magicsock.ConfigureRelay(serverURL, newToken, d.SelfNodeID())
	}
	return newToken, nil
}

func (d *Daemon) doAuthedServerJSON(ctx context.Context, method, path string, reqBody any, respOut any) (int, error) {
	serverURL, token, err := d.ensureFreshToken(ctx)
	if err != nil {
		return http.StatusUnauthorized, err
	}
	status, err := d.doServerJSONWithStatus(ctx, serverURL, token, method, path, reqBody, respOut)
	if err != nil && status == http.StatusUnauthorized {
		if refreshedToken, rerr := d.forceRefreshToken(ctx, serverURL); rerr == nil && refreshedToken != "" {
			return d.doServerJSONWithStatus(ctx, serverURL, refreshedToken, method, path, reqBody, respOut)
		}
	}
	return status, err
}

func (d *Daemon) doServerJSON(ctx context.Context, serverURL, bearerToken, method, path string, reqBody any, respOut any) error {
	_, err := d.doServerJSONWithStatus(ctx, serverURL, bearerToken, method, path, reqBody, respOut)
	return err
}

func (d *Daemon) doServerJSONWithStatus(ctx context.Context, serverURL, bearerToken, method, path string, reqBody any, respOut any) (int, error) {
	var bodyReader io.Reader
	if reqBody != nil {
		raw, err := json.Marshal(reqBody)
		if err != nil {
			return 0, err
		}
		bodyReader = bytes.NewReader(raw)
	}
	fullURL := strings.TrimRight(serverURL, "/") + path
	req, err := http.NewRequestWithContext(ctx, method, fullURL, bodyReader)
	if err != nil {
		return 0, err
	}
	if reqBody != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	req.Header.Set("Accept", "application/json")
	if bearerToken != "" {
		req.Header.Set("Authorization", "Bearer "+bearerToken)
	}

	resp, err := d.httpClient.Do(req)
	if err != nil {
		return http.StatusBadGateway, err
	}
	defer resp.Body.Close()

	respBytes, err := io.ReadAll(io.LimitReader(resp.Body, 4*1024*1024))
	if err != nil {
		return resp.StatusCode, err
	}
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		var errEnv struct {
			Error        string `json:"error"`
			TOTPRequired bool   `json:"totpRequired"`
		}
		if json.Unmarshal(respBytes, &errEnv) == nil && (errEnv.Error != "" || errEnv.TOTPRequired) {
			msg := errEnv.Error
			if msg == "" {
				msg = fmt.Sprintf("server HTTP %d", resp.StatusCode)
			}
			return resp.StatusCode, &ServerAPIError{
				StatusCode:   resp.StatusCode,
				Message:      msg,
				TOTPRequired: errEnv.TOTPRequired,
			}
		}
		return resp.StatusCode, &ServerAPIError{
			StatusCode: resp.StatusCode,
			Message:    fmt.Sprintf("server HTTP %d: %s", resp.StatusCode, strings.TrimSpace(string(respBytes))),
		}
	}
	if respOut != nil && len(bytes.TrimSpace(respBytes)) > 0 {
		if err := json.Unmarshal(respBytes, respOut); err != nil {
			return resp.StatusCode, fmt.Errorf("decode response from %s: %w", path, err)
		}
	}
	return resp.StatusCode, nil
}

func (d *Daemon) ensureSignalLoop() {
	d.sigMu.Lock()
	if d.sigLoopCancel != nil {
		d.sigMu.Unlock()
		return
	}
	sigCtx, cancel := context.WithCancel(d.ctx)
	d.sigLoopCancel = cancel
	d.sigMu.Unlock()

	d.wg.Add(1)
	go func() {
		defer d.wg.Done()
		d.runSignalLoop(sigCtx)
	}()
}

func (d *Daemon) stopSignalLoop() {
	d.sigMu.Lock()
	cancel := d.sigLoopCancel
	d.sigLoopCancel = nil
	conn := d.sigConn
	d.sigConn = nil
	d.sigMu.Unlock()

	d.signalConnected.Store(false)
	if cancel != nil {
		cancel()
	}
	if conn != nil {
		_ = conn.Close()
	}
}

func (d *Daemon) runSignalLoop(ctx context.Context) {
	backoff := 400 * time.Millisecond

	for {
		select {
		case <-ctx.Done():
			return
		default:
		}

		serverURL, token, err := d.ensureFreshToken(ctx)
		if err == nil {
			if d.needsServerResync.Swap(false) {
				if serr := d.syncWithServer(ctx); serr == nil {
					if u, t, ferr := d.ensureFreshToken(ctx); ferr == nil {
						serverURL, token = u, t
					}
				} else if ctx.Err() == nil {
					d.needsServerResync.Store(true)
				}
			}
			selfID := d.SelfNodeID()
			if d.magicsock != nil {
				d.magicsock.ConfigureRelay(serverURL, token, selfID)
			}

			dialSignal := func(u, tok, nid string) (*websocket.Conn, *http.Response, error) {
				q := url.Values{}
				q.Set("nodeId", nid)
				wsURL, uerr := toWebSocketURL(u, "/ws/signal", q)
				if uerr != nil {
					return nil, nil, uerr
				}
				hdr := http.Header{}
				hdr.Set("Authorization", "Bearer "+tok)
				dialer := d.wsDialer
				if dialer == nil {
					dialer = &websocket.Dialer{HandshakeTimeout: 8 * time.Second}
				}
				return dialer.DialContext(ctx, wsURL, hdr)
			}

			conn, wsResp, derr := dialSignal(serverURL, token, selfID)
			if derr != nil && wsResp != nil && wsResp.StatusCode == http.StatusUnauthorized {
				if wsResp.Body != nil {
					_ = wsResp.Body.Close()
				}
				if refreshed, rerr := d.forceRefreshToken(ctx, serverURL); rerr == nil && refreshed != "" {
					token = refreshed
					conn, wsResp, derr = dialSignal(serverURL, token, selfID)
				}
			}
			if derr != nil && wsResp != nil && wsResp.StatusCode == http.StatusNotFound {
				if wsResp.Body != nil {
					_ = wsResp.Body.Close()
				}
				// Node record was deleted/retired on server or missed initial registration during server restart:
				// re-register with hardware machineId + Ed25519 PoP and retry signaling immediately.
				if serr := d.syncWithServer(ctx); serr == nil {
					if u, t, ferr := d.ensureFreshToken(ctx); ferr == nil {
						serverURL, token = u, t
					}
					selfID = d.SelfNodeID()
					if d.magicsock != nil {
						d.magicsock.ConfigureRelay(serverURL, token, selfID)
					}
					conn, wsResp, derr = dialSignal(serverURL, token, selfID)
				}
			}
			if derr != nil && wsResp != nil && wsResp.Body != nil {
				_ = wsResp.Body.Close()
			}
			if derr == nil {
				d.needsServerResync.Store(false)
				backoff = 400 * time.Millisecond
				d.handleSignalSession(ctx, conn)
				// On disconnect (e.g. server redeploy/restart), re-sync registration/peers on next attempt.
				d.needsServerResync.Store(true)
			}
		}

		timer := time.NewTimer(backoff)
		select {
		case <-ctx.Done():
			timer.Stop()
			return
		case <-timer.C:
		}
		if backoff < 5*time.Second {
			backoff *= 2
		}
	}
}

func (d *Daemon) handleSignalSession(ctx context.Context, conn *websocket.Conn) {
	d.sigMu.Lock()
	d.sigConn = conn
	d.sigMu.Unlock()
	d.signalConnected.Store(true)
	d.signalMetricsNs.Store(int64(d.cfg.SignalMetricsInterval))

	defer func() {
		d.signalConnected.Store(false)
		d.sigMu.Lock()
		if d.sigConn == conn {
			d.sigConn = nil
		}
		d.sigMu.Unlock()
		_ = conn.Close()
	}()

	// Send initial hello with latest NATType, candidate endpoints, physical LAN subnets, and HomeRelayID
	d.stateMu.RLock()
	homeRelay := d.homeRelayID
	hello := proto.SignalEnvelope{
		Type:        "hello",
		FromNodeID:  d.identity.NodeID,
		NATType:     d.selfNAT,
		HomeRelayID: homeRelay,
		Endpoints:   append([]proto.CandidateEndpoint(nil), d.selfEndpoints...),
		LANSubnets:  append([]string(nil), d.selfLANSubnets...),
		Timestamp:   time.Now().Unix(),
	}
	d.stateMu.RUnlock()
	if hello.HomeRelayID == "" && d.magicsock != nil {
		hello.HomeRelayID = d.magicsock.HomeRelayID()
	}
	_ = d.sendSignalEnvelope(hello)

	done := make(chan struct{})
	defer close(done)
	go func() {
		select {
		case <-ctx.Done():
			_ = conn.Close()
		case <-done:
		}
	}()

	// Lightweight adaptive host metrics piggyback over /ws/signal (~100 bytes)
	go d.runSignalMetricsPiggyback(ctx, done)

	for {
		_, rawMsg, err := conn.ReadMessage()
		if err != nil {
			return
		}
		var env proto.SignalEnvelope
		if err := json.Unmarshal(rawMsg, &env); err != nil {
			return
		}
		d.processSignalEnvelopeWithFields(env, signalPolicyFieldPresence(rawMsg))
	}
}

func (d *Daemon) runSignalMetricsPiggyback(ctx context.Context, done <-chan struct{}) {
	sampler := newScalarMetricsSampler()

	emitIfAllowed := func() {
		if !d.GetSelfPolicy().AllowHostMetrics {
			return
		}
		sample := sampler.Sample(time.Now().UTC())
		_ = d.sendSignalEnvelope(proto.SignalEnvelope{
			Type:    "metrics",
			Metrics: &sample,
		})
	}

	// Send initial snapshot promptly after joining /ws/signal when AllowHostMetrics is enabled
	emitIfAllowed()

	timer := time.NewTimer(d.CurrentSignalMetricsInterval())
	defer timer.Stop()

	for {
		select {
		case <-ctx.Done():
			return
		case <-done:
			return
		case <-d.signalMetricsWakeCh:
			if !timer.Stop() {
				select {
				case <-timer.C:
				default:
				}
			}
			emitIfAllowed()
			timer.Reset(d.CurrentSignalMetricsInterval())
		case <-timer.C:
			emitIfAllowed()
			timer.Reset(d.CurrentSignalMetricsInterval())
		}
	}
}

func (d *Daemon) sendSignalEnvelope(env proto.SignalEnvelope) error {
	d.sigMu.Lock()
	conn := d.sigConn
	d.sigMu.Unlock()
	if conn == nil {
		return errors.New("signal websocket not connected")
	}
	d.sigWriteMu.Lock()
	defer d.sigWriteMu.Unlock()
	_ = conn.SetWriteDeadline(time.Now().Add(5 * time.Second))
	return conn.WriteJSON(env)
}

type signalPolicyPresence struct {
	hasHostSSH       bool
	hasLocalForwards bool
}

func signalPolicyFieldPresence(rawMsg []byte) signalPolicyPresence {
	var env struct {
		Node map[string]json.RawMessage `json:"node"`
	}
	if err := json.Unmarshal(rawMsg, &env); err != nil || env.Node == nil {
		return signalPolicyPresence{}
	}
	_, hasSSH := env.Node["allowHostSSH"]
	_, hasLF := env.Node["allowLocalForwards"]
	return signalPolicyPresence{
		hasHostSSH:       hasSSH,
		hasLocalForwards: hasLF,
	}
}

func signalPolicyHasHostSSHField(rawMsg []byte) bool {
	return signalPolicyFieldPresence(rawMsg).hasHostSSH
}

func (d *Daemon) processSignalEnvelope(env proto.SignalEnvelope) {
	d.processSignalEnvelopeWithFields(env, signalPolicyPresence{hasHostSSH: true, hasLocalForwards: true})
}

func (d *Daemon) processSignalEnvelopeWithMeta(env proto.SignalEnvelope, policyHasHostSSHField bool) {
	d.processSignalEnvelopeWithFields(env, signalPolicyPresence{hasHostSSH: policyHasHostSSHField, hasLocalForwards: policyHasHostSSHField})
}

func (d *Daemon) processSignalEnvelopeWithFields(env proto.SignalEnvelope, presence signalPolicyPresence) {
	selfID := d.SelfNodeID()

	switch env.Type {
	case "peers_snapshot":
		d.stateMu.Lock()
		srvURL := d.session.ServerURL
		if len(env.RelayRegions) > 0 {
			d.relayRegions = append([]proto.RelayRegion(nil), env.RelayRegions...)
		}
		d.stateMu.Unlock()
		if (env.UDPRelayPort > 0 && env.UDPRelayToken != "") || len(env.RelayRegions) > 0 {
			d.magicsock.ConfigureRelayRegionsAsync(srvURL, env.UDPRelayPort, env.UDPRelayToken, env.RelayRegions)
		}
		d.stateMu.Lock()
		present := make(map[string]bool, len(env.Peers))
		pinnedChanged := false
		for _, p := range env.Peers {
			if p.ID == "" || p.ID == selfID {
				continue
			}
			present[p.ID] = true
			if d.applyTOFUAndStorePeerLocked(p) {
				pinnedChanged = true
			}
		}
		var removedIDs []string
		for existingID := range d.peers {
			if !present[existingID] {
				delete(d.peers, existingID)
				delete(d.peerMeta, existingID)
				delete(d.peerLatestKeys, existingID)
				delete(d.peerKeyConflict, existingID)
				d.removePeerKeyIndexLocked(existingID)
				removedIDs = append(removedIDs, existingID)
			}
		}
		var pinnedSnap map[string]string
		if pinnedChanged {
			pinnedSnap = copyStringMap(d.knownPeerKeys)
		}
		prewarmList := make([]proto.NodeInfo, 0, len(d.peers))
		for pid, peer := range d.peers {
			if !d.peerKeyConflict[pid] {
				prewarmList = append(prewarmList, peer)
			}
		}
		d.stateMu.Unlock()
		if len(env.RevokedGrants) > 0 || len(env.RevokedShares) > 0 {
			d.ReconcileRevocations(env.RevokedGrants, env.RevokedShares)
		}
		for _, rid := range removedIDs {
			d.closePeerConnImmediate(rid)
		}
		if pinnedChanged {
			_ = saveKnownPeerKeys(d.cfg.StateDir, pinnedSnap)
		}
		d.prewarmPeerDirectPaths(prewarmList)

	case "peer_update":
		if env.Node != nil && env.Node.ID != "" && env.Node.ID != selfID {
			d.UpsertPeer(*env.Node)
		}

	case "punch_start":
		if !d.GetNetPreferences().DirectOnly {
			d.magicsock.WakeRelay()
		}
		d.magicsock.sendUDPRelayRegister()
		if env.FromNodeID != "" && env.FromNodeID != selfID {
			var punchTarget proto.NodeInfo
			var allowPunch bool
			var pinnedSnap map[string]string

			d.stateMu.Lock()
			peer, exists := d.peers[env.FromNodeID]
			conflict := d.peerKeyConflict[env.FromNodeID]
			if exists {
				if !peer.PendingApproval && !conflict {
					if env.NATType != "" {
						peer.NATType = env.NATType
					}
					if len(env.Endpoints) > 0 {
						peer.Endpoints = env.Endpoints
					}
					d.peers[env.FromNodeID] = peer
					punchTarget = peer
					allowPunch = true
				}
			} else if env.Node != nil && env.Node.ID == env.FromNodeID && !env.Node.PendingApproval && env.Node.PublicKey != "" {
				if pubBytes, err := DecodeEd25519PublicKey(env.Node.PublicKey); err == nil {
					canon := encodeEd25519Base64(pubBytes)
					if pinned, hasPin := d.knownPeerKeys[env.FromNodeID]; !hasPin || pinned == "" {
						d.knownPeerKeys[env.FromNodeID] = canon
						d.peerKeyConflict[env.FromNodeID] = false
						pinnedSnap = copyStringMap(d.knownPeerKeys)
					} else if pinned != canon {
						d.peerKeyConflict[env.FromNodeID] = true
						d.peerLatestKeys[env.FromNodeID] = canon
					}
					if !d.peerKeyConflict[env.FromNodeID] {
						transient := *env.Node
						transient.PublicKey = canon
						if env.NATType != "" {
							transient.NATType = env.NATType
						}
						if len(env.Endpoints) > 0 {
							transient.Endpoints = env.Endpoints
						}
						d.punchPeers[env.FromNodeID] = transient
						d.indexPeerKeyLocked(env.FromNodeID, canon, false)
						punchTarget = transient
						allowPunch = true
					}
				}
			}
			selfNAT := d.selfNAT
			d.stateMu.Unlock()

			if pinnedSnap != nil {
				_ = saveKnownPeerKeys(d.cfg.StateDir, pinnedSnap)
			}
			if allowPunch {
				d.magicsock.StartPunch(d.ctx, selfNAT, punchTarget)
			}
		}

	case "grant_revoked":
		grantID := strings.TrimSpace(env.GrantID)
		shareID := strings.TrimSpace(env.ShareID)
		// Single-grant revoke frames carry ShareID as metadata for callers/tests; only blacklist
		// ShareID when the share code itself was revoked (ShareRevoked=true or GrantID is empty).
		if grantID != "" && !env.ShareRevoked {
			shareID = ""
		}
		expUnix := env.RevokedExpiresAt
		if expUnix <= 0 {
			expUnix = proto.RevocationExpiryUnix(time.Now(), nil)
		}
		d.revokeGrantOrShareWithExpiry(grantID, shareID, expUnix)

	case "policy_updated":
		if env.Node != nil {
			if env.Node.ID == selfID {
				d.applyRemoteSelfPolicyUpdateWithPresence(*env.Node, presence)
			} else {
				d.UpsertPeer(*env.Node)
			}
		}

	case "metrics_rate":
		if env.IntervalSeconds > 0 {
			sec := env.IntervalSeconds
			if sec < 1 {
				sec = 1
			}
			if sec > 120 {
				sec = 120
			}
			newDur := time.Duration(sec) * time.Second
			prev := d.signalMetricsNs.Swap(int64(newDur))
			if prev != int64(newDur) {
				d.wakeSignalMetricsLoop()
			}
		}

	case "ping":
		_ = d.sendSignalEnvelope(proto.SignalEnvelope{
			Type:       "pong",
			FromNodeID: selfID,
			Timestamp:  time.Now().Unix(),
		})
	case "pong":
		if (env.UDPRelayPort > 0 && env.UDPRelayToken != "") || len(env.RelayRegions) > 0 {
			d.stateMu.Lock()
			srvURL := d.session.ServerURL
			if len(env.RelayRegions) > 0 {
				d.relayRegions = append([]proto.RelayRegion(nil), env.RelayRegions...)
			}
			regions := append([]proto.RelayRegion(nil), d.relayRegions...)
			d.stateMu.Unlock()
			d.magicsock.ConfigureRelayRegionsAsync(srvURL, env.UDPRelayPort, env.UDPRelayToken, regions)
		}
	}
}

// GetHomeRelayID returns the node's lowest-RTT regional relay identifier.
func (d *Daemon) GetHomeRelayID() string {
	d.stateMu.RLock()
	id := d.homeRelayID
	d.stateMu.RUnlock()
	if id == "" && d.magicsock != nil {
		id = d.magicsock.HomeRelayID()
	}
	return id
}

func (d *Daemon) onHomeRelayChanged(regionID string, _ time.Duration) {
	regionID = strings.TrimSpace(regionID)
	if regionID == "" {
		return
	}
	d.stateMu.Lock()
	changed := d.homeRelayID != regionID
	d.homeRelayID = regionID
	selfID := d.identity.NodeID
	nat := d.selfNAT
	eps := append([]proto.CandidateEndpoint(nil), d.selfEndpoints...)
	subnets := append([]string(nil), d.selfLANSubnets...)
	d.stateMu.Unlock()

	if changed && d.signalConnected.Load() {
		_ = d.sendSignalEnvelope(proto.SignalEnvelope{
			Type:        "hello",
			FromNodeID:  selfID,
			NATType:     nat,
			HomeRelayID: regionID,
			Endpoints:   eps,
			LANSubnets:  subnets,
			Timestamp:   time.Now().Unix(),
		})
	}
}

// Helper used by control.go for parsing optional query integers.
func parseUint16Query(s string, fallback uint16) uint16 {
	v, err := strconv.Atoi(strings.TrimSpace(s))
	if err != nil || v <= 0 || v > 65535 {
		return fallback
	}
	return uint16(v)
}

func encodeBase64Std(b []byte) string {
	const std = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
	// 32 bytes -> 44 chars
	out := make([]byte, ((len(b)+2)/3)*4)
	di, si := 0, 0
	n := (len(b) / 3) * 3
	for si < n {
		val := uint(b[si+0])<<16 | uint(b[si+1])<<8 | uint(b[si+2])
		out[di+0] = std[val>>18&0x3F]
		out[di+1] = std[val>>12&0x3F]
		out[di+2] = std[val>>6&0x3F]
		out[di+3] = std[val&0x3F]
		si += 3
		di += 4
	}
	rem := len(b) - si
	if rem == 1 {
		val := uint(b[si+0]) << 16
		out[di+0] = std[val>>18&0x3F]
		out[di+1] = std[val>>12&0x3F]
		out[di+2] = '='
		out[di+3] = '='
	} else if rem == 2 {
		val := uint(b[si+0])<<16 | uint(b[si+1])<<8
		out[di+0] = std[val>>18&0x3F]
		out[di+1] = std[val>>12&0x3F]
		out[di+2] = std[val>>6&0x3F]
		out[di+3] = '='
	}
	return string(out)
}

func localSubnetPolicyEscalates(oldPol, nextPol proto.SubnetPolicy) bool {
	oldMode := oldPol.Mode
	if oldMode == "" {
		oldMode = proto.SubnetNone
	}
	nextMode := nextPol.Mode
	if nextMode == "" {
		nextMode = proto.SubnetNone
	}
	if nextMode == proto.SubnetNone {
		return false
	}
	if oldMode == proto.SubnetNone || oldMode != nextMode {
		return true
	}
	if nextMode == proto.SubnetCustomList {
		oldSet := make(map[string]bool, len(oldPol.AllowedRules))
		for _, r := range oldPol.AllowedRules {
			if t := strings.TrimSpace(r); t != "" {
				oldSet[t] = true
			}
		}
		for _, r := range nextPol.AllowedRules {
			if t := strings.TrimSpace(r); t != "" && !oldSet[t] {
				return true
			}
		}
	}
	return false
}

// applyRemoteSelfPolicyUpdate enforces Zero-Trust local policy authority:
// Remote WSS policy_updated frames MAY always revoke/tighten capabilities (emergency kill-switch),
// but MUST NEVER escalate AllowHostPTY, AllowHostSSH/HostSSHPort, or ActAsConnector/SubnetPolicy
// unless cryptographically signed by THIS node's own Ed25519 private key.
func (d *Daemon) applyRemoteSelfPolicyUpdate(remote proto.NodeInfo) {
	d.applyRemoteSelfPolicyUpdateWithPresence(remote, signalPolicyPresence{hasHostSSH: true, hasLocalForwards: true})
}

func (d *Daemon) applyRemoteSelfPolicyUpdateWithHostSSHField(remote proto.NodeInfo, hasHostSSHField bool) {
	d.applyRemoteSelfPolicyUpdateWithPresence(remote, signalPolicyPresence{hasHostSSH: hasHostSSHField, hasLocalForwards: hasHostSSHField})
}

func (d *Daemon) applyRemoteSelfPolicyUpdateWithPresence(remote proto.NodeInfo, presence signalPolicyPresence) {
	cur := d.GetSelfPolicy()
	if !presence.hasHostSSH {
		// Legacy coordination servers omit "allowHostSSH" entirely; preserve local HostSSH policy
		// so a legacy policy_updated echo never silently disables an active local SSH tunnel.
		remote.AllowHostSSH = cur.AllowHostSSH
		remote.HostSSHPort = cur.HostSSHPort
		remote.HostSSHUser = cur.HostSSHUser
	}
	if !presence.hasLocalForwards {
		remote.AllowLocalForwards = cur.AllowLocalForwards
		remote.LocalForwardPorts = append([]int(nil), cur.LocalForwardPorts...)
	}
	if remote.HostSSHPort < 0 || remote.HostSSHPort > 65535 {
		return
	}
	incoming := proto.NodeSelfPolicy{
		AllowHostMetrics:         remote.AllowHostMetrics,
		AllowHostPTY:             remote.AllowHostPTY,
		AllowHostSSH:             remote.AllowHostSSH,
		HostSSHPort:              remote.HostSSHPort,
		HostSSHUser:              remote.HostSSHUser,
		AllowLocalForwards:       remote.AllowLocalForwards,
		LocalForwardPorts:        remote.LocalForwardPorts,
		AllowReadOnlyTriageAgent: remote.AllowReadOnlyTriageAgent,
		ActAsConnector:           remote.ActAsConnector,
		SubnetPolicy:             remote.SubnetPolicy,
		SignedAt:                 remote.PolicySignedAt,
		Signature:                remote.PolicySignature,
	}

	escalatesPTY := incoming.AllowHostPTY && !cur.AllowHostPTY
	escalatesHostSSH := proto.HostSSHPolicyEscalates(cur.AllowHostSSH, cur.HostSSHPort, incoming.AllowHostSSH, incoming.HostSSHPort)
	escalatesLocalFwd := proto.LocalForwardPolicyEscalates(cur.AllowLocalForwards, cur.LocalForwardPorts, incoming.AllowLocalForwards, incoming.LocalForwardPorts)
	escalatesTriage := incoming.AllowReadOnlyTriageAgent && !cur.AllowReadOnlyTriageAgent
	escalatesConn := (incoming.ActAsConnector && !cur.ActAsConnector) ||
		(incoming.ActAsConnector && localSubnetPolicyEscalates(cur.SubnetPolicy, incoming.SubnetPolicy))

	if escalatesPTY || escalatesHostSSH || escalatesLocalFwd || escalatesTriage || escalatesConn {
		if err := proto.VerifyNodeSelfPolicy(d.SelfNodeID(), incoming, d.pubKey, time.Now()); err != nil {
			// Block unauthorized remote privilege escalation while honoring any safe non-escalating revocations!
			safe := cur
			safe.AllowHostMetrics = incoming.AllowHostMetrics
			if !incoming.AllowHostPTY {
				safe.AllowHostPTY = false
			}
			if !incoming.AllowHostSSH {
				safe.AllowHostSSH = false
			}
			if !incoming.AllowLocalForwards {
				safe.AllowLocalForwards = false
			}
			if !incoming.AllowReadOnlyTriageAgent {
				safe.AllowReadOnlyTriageAgent = false
			}
			if !incoming.ActAsConnector {
				safe.ActAsConnector = false
				safe.SubnetPolicy = proto.SubnetPolicy{Mode: proto.SubnetNone}
			}
			_ = d.SetSelfPolicyLocal(safe)
			return
		}
	}

	nextPort := cur.EffectiveHostSSHPort()
	if incoming.AllowHostSSH {
		nextPort = proto.NormalizeHostSSHPort(incoming.HostSSHPort)
	} else if incoming.HostSSHPort > 0 {
		nextPort = incoming.HostSSHPort
	}

	_ = d.SetSelfPolicyLocal(proto.NodeSelfPolicy{
		AllowHostMetrics:         incoming.AllowHostMetrics,
		AllowHostPTY:             incoming.AllowHostPTY,
		AllowHostSSH:             incoming.AllowHostSSH,
		HostSSHPort:              nextPort,
		HostSSHUser:              incoming.HostSSHUser,
		AllowLocalForwards:       incoming.AllowLocalForwards,
		LocalForwardPorts:        incoming.LocalForwardPorts,
		AllowReadOnlyTriageAgent: incoming.AllowReadOnlyTriageAgent,
		ActAsConnector:           incoming.ActAsConnector,
		SubnetPolicy:             incoming.SubnetPolicy,
	})
}
