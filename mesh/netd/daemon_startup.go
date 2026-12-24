package netd

import (
	"context"
	"crypto/ed25519"
	"crypto/tls"
	"errors"
	"fmt"
	"log"
	"net/http"
	"os"
	"runtime"
	"sync"
	"time"

	"github.com/gorilla/websocket"
	"github.com/quic-go/quic-go"

	"sshmon/mesh/conn/bypass"
	"sshmon/mesh/connsvc"
	"sshmon/mesh/proto"
	"sshmon/mesh/ptyhost"
)

type Config struct {
	StateDir                 string
	ControlSocket            string
	UDPPort                  int
	STUNAddr1                string           // Optional override; defaults to <serverHost>:3478
	STUNAddr2                string           // Optional override; defaults to <serverHost>:3479
	MetricsInterval          time.Duration    // Defaults to 1s (QUIC PEER_METRICS stream)
	SignalMetricsInterval    time.Duration    // Defaults to 15s (/ws/signal scalar piggyback)
	ConnService              *connsvc.Service // Optional host-owned service, which can outlive this daemon.
	SandboxInProcess         bool             // App Sandbox in-process bridge mode: zero child-process helpers & AllowHostPTY disabled by default
	MachineID                string           // Optional raw hardware/device machine ID override (hashed with domain separation before use)
	DisableHardwareMachineID bool             // Disable OS hardware ID and device_machine_id file lookup
	LANMulticastPort         int              // Optional LAN discovery multicast port override (0 = default 41829, <0 = disable)
	Executable               ExecutableImage  // Executable to watch for replacement (P2-11 patch F.2); zero = not watched
	LockWait                 time.Duration    // How long to wait for the state directory lock (0 = try once, LockWaitForever = no deadline)
	Context                  context.Context  // Cancels the lock wait. Nil waits out LockWait. Does not shut down a running daemon; the caller Closes.
}

// NewDaemon takes the state directory lock before it reads the node identity,
// binds the control socket, or contacts the server. A second netd for the same
// directory waits up to cfg.LockWait, then fails with ErrStateDirLocked having
// touched nothing. A cancelled cfg.Context abandons that wait and returns the
// context error without holding the lock.
func NewDaemon(cfg Config) (*Daemon, error) {
	if err := prepareDaemonConfig(&cfg); err != nil {
		return nil, err
	}
	lock, err := acquireStateDirLock(cfg.Context, cfg.StateDir, cfg.LockWait)
	if err != nil {
		return nil, err
	}
	d, err := newLockedDaemon(cfg, lock)
	if err != nil {
		lock.Release()
		return nil, err
	}
	return d, nil
}

func newLockedDaemon(cfg Config, lock *stateDirLock) (*Daemon, error) {
	machineID := resolveMachineID(cfg)
	id, pub, priv, err := loadOrCreateIdentityWithMachineID(cfg.StateDir, machineID)
	if err != nil {
		return nil, err
	}
	applyStartupPolicy(cfg, id)
	sess, err := loadSession(cfg.StateDir)
	if err != nil {
		return nil, err
	}
	tlsCert, err := BuildNodeTLSCertificate(priv, id.NodeID)
	if err != nil {
		return nil, err
	}

	d := newDaemonState(cfg, id, machineID, pub, priv, tlsCert, sess)
	d.stateLock = lock
	if err := d.startConnectionService(); err != nil {
		d.cancel()
		return nil, err
	}
	// Bind the loaded account before either a fresh or host-owned service
	// starts serving this daemon's requests.
	disconnect := d.Service.AdvanceAccount(sess.accountUserID())
	disconnect()
	if err := d.startMeshTransport(); err != nil {
		d.cancel()
		if cfg.ConnService == nil {
			d.Service.Close()
		}
		return nil, err
	}
	d.watchConnPreferences()
	return d, nil
}

func prepareDaemonConfig(cfg *Config) error {
	cfg.StateDir = ExpandPath(cfg.StateDir)
	cfg.ControlSocket = ExpandPath(cfg.ControlSocket)
	if cfg.StateDir == "" {
		return errors.New("--state-dir is required")
	}
	if err := EnsureSecureDir(cfg.StateDir); err != nil {
		return err
	}
	if cfg.MetricsInterval <= 0 {
		cfg.MetricsInterval = time.Second
	}
	if cfg.SignalMetricsInterval <= 0 {
		cfg.SignalMetricsInterval = 15 * time.Second
	}
	return nil
}

func applyStartupPolicy(cfg Config, id *persistedIdentity) {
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
}

func newDaemonState(cfg Config, id *persistedIdentity, machineID string, pub ed25519.PublicKey, priv ed25519.PrivateKey, tlsCert tls.Certificate, sess *persistedSession) *Daemon {
	ctx, cancel := context.WithCancel(context.Background())
	netPrefs := loadNetPreferences(cfg.StateDir)
	revokedGrants, revokedShares := loadRevocations(cfg.StateDir, time.Now())
	d := &Daemon{
		cfg:                 cfg,
		metricsInterval:     cfg.MetricsInterval,
		ctx:                 ctx,
		cancel:              cancel,
		shutdownCh:          make(chan struct{}),
		machineID:           machineID,
		pubKey:              pub,
		privKey:             priv,
		tlsCert:             tlsCert,
		punchPeers:          make(map[string]proto.NodeInfo),
		peerPubByID:         make(map[string]ed25519.PublicKey),
		peerIDByPubKey:      make(map[[ed25519.PublicKeySize]byte]string),
		knownPeerKeys:       loadKnownPeerKeys(cfg.StateDir),
		peerLatestKeys:      make(map[string]string),
		tlsSessionCache:     tls.NewLRUClientSessionCache(64),
		activeConns:         make(map[string]*peerConnEntry),
		dialLocks:           make(map[string]*sync.Mutex),
		upgradingPeers:      make(map[string]*directUpgradeFlight),
		directUpgradeSubs:   make(map[string][]chan struct{}),
		revokedGrants:       revokedGrants,
		revokedShares:       revokedShares,
		grantStreams:        make(map[uint64]*activeGrantStream),
		resumableManager:    newResumableSessionManager(),
		signalMetricsWakeCh: make(chan struct{}, 1),
	}
	d.updateState(func(tx *stateTx) { tx.initialize(id, sess, netPrefs) })
	if d.agentHookAllowed() {
		d.ptyManager = ptyhost.NewHost(ptyhost.WithSessionCountChanged(d.ptySessionCountChanged))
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
	return d
}

func (d *Daemon) startMeshTransport() error {
	// Only the daemon knows the saved DirectOnly preference to report before MagicSock starts.
	relayOnly := os.Getenv("AIRTTY_DEBUG_RELAY_ONLY") == "1"
	if relayOnly {
		log.Printf("[netd] WARNING: AIRTTY_DEBUG_RELAY_ONLY=1 (debug only) forces relay for all Mesh peers and overrides DirectOnly (configured=%t)", d.netPrefs.DirectOnly)
	}
	ms, err := newMagicSock(d.cfg.UDPPort, d.identity.NodeID, d.pubKey, d.privKey, d.lookupPeerPublicKey, d.onDirectReady, d.publishDaemonStatusChange, relayOnly)
	if err != nil {
		return err
	}
	ms.SetRelayAuthProvider(d.provideRelayAuth)
	ms.SetHomeRelayCallback(d.onHomeRelayChanged)
	d.magicsock = ms
	d.portMapper = NewPortMapper(ms.UDPPort(), d.netPrefs.EnablePortMap)
	d.portMapper.statusChanged = d.publishDaemonStatusChange

	// Discover initial local interface candidates and LAN subnets immediately (with accurate dual IPv4/IPv6 ports)
	cands, subnets, hasIPv6 := DiscoverLocalInterfacesDualPort(ms.UDPPort(), ms.UDP6Port())
	d.updateState(func(tx *stateTx) { tx.initializeNetwork(hasIPv6, cands, subnets) })

	d.quicTransport = &quic.Transport{
		Conn:               ms,
		ConnectionIDLength: 8,
	}

	serverTLS := BuildServerTLSConfig(d.tlsCert, d.verifyInboundHandshakeCaller)
	ln, err := d.quicTransport.Listen(serverTLS, serverQUICConfig())
	if err != nil {
		_ = ms.Close()
		return fmt.Errorf("listen quic: %w", err)
	}
	d.quicListener = ln

	if err := d.initAgentBroker(); err != nil {
		_ = ln.Close()
		_ = ms.Close()
		return fmt.Errorf("init agent broker: %w", err)
	}
	return nil
}

// closeMeshTransport mirrors startMeshTransport and waits for every worker.
func (d *Daemon) closeMeshTransport() {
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
}

func (d *Daemon) startConnectionService() error {
	if d.cfg.ConnService != nil {
		d.Service = d.cfg.ConnService
		return nil
	}
	executable, _ := os.Executable()
	hooks := ConnServiceHooks(func() (*Daemon, error) { return d, nil }, connsvc.Hooks{
		StateDir: d.cfg.StateDir, Caps: platformCaps(), PTYHost: d.ptyManager,
		LocalPTYCaller: d.connLocalPTYCaller, Executable: executable, ControlSocket: d.cfg.ControlSocket,
		RefreshMeshNetwork: d.RefreshMeshNetwork,
	})
	svc, err := connsvc.New(hooks)
	if err != nil {
		return fmt.Errorf("initialize connection service: %w", err)
	}
	d.Service = svc
	return nil
}
