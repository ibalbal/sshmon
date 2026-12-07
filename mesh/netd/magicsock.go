package netd

import (
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"crypto/subtle"
	"encoding/binary"
	"errors"
	"fmt"
	"log"
	"math/big"
	"net"
	"net/http"
	"net/netip"
	"net/url"
	"sort"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"

	"github.com/gorilla/websocket"
	"sshmon/mesh/proto"
)

const (
	stunMagicCookie uint32 = 0x2112A442

	stunBindingRequest  uint16 = 0x0001
	stunBindingResponse uint16 = 0x0101

	stunAttrMappedAddress    uint16 = 0x0001
	stunAttrXorMappedAddress uint16 = 0x0020

	discoMagic       = "SMDC"
	discoVersion     = byte(1)
	discoTypePing    = byte(1)
	discoTypePong    = byte(2)
	discoFixedPrefix = 4 + 1 + 1 + 12 + 8 + ed25519.PublicKeySize // 58 bytes

	udpRelayMagic        = "SMUR"
	udpRelayVersion      = byte(1)
	udpRelayTypeRegister = byte(1)
	udpRelayTypePong     = byte(2)
	udpRelayTypeData     = byte(3)
	udpRelayTokenSize    = 24
	udpRelayFreshWindow  = 55 * time.Second

	relayHeaderSize         = 36
	defaultKeepalivePeriod  = 12 * time.Second
	directPathFreshDuration = 65 * time.Second
	sentNonceMaxEntries     = 1024
	sentNonceMaxAge         = 15 * time.Second
	discoQueueSize          = 256
	discoWorkerCount        = 2
	birthdayAuxSocketCount  = 128
	birthdayConeSpreadCount = 256
	relayPingPeriod         = 25 * time.Second
	relayReadTimeout        = 75 * time.Second
	relayTxQueueSize        = 256
	relayDialTimeout        = 8 * time.Second
	relayWriteTimeout       = 5 * time.Second
	relayMinDialCooldown    = 200 * time.Millisecond
	relayMaxDialCooldown    = 2 * time.Second
	pooledPacketSize        = 2048
)

// DefaultPublicSTUNServers are fast, globally/China-accessible RFC 5389 STUN endpoints used
// as secondary-IP probes for true dual-IP Symmetric NAT detection and fallback when the
// self-hosted server's UDP STUN ports are closed or proxied.
var DefaultPublicSTUNServers = []string{
	"stun.chat.bilibili.com:3478",
	"stun.miwifi.com:3478",
	"stun.cloudflare.com:3478",
}

// NATProbeOptions controls multi-STUN, IPv6 STUN, and UPnP/NAT-PMP endpoint injection.
type NATProbeOptions struct {
	EnablePublicSTUN  bool
	PublicSTUNServers []string
	MappedEndpoint    netip.AddrPort
	MappedIsGlobal    bool
	MappedProtocol    string
}

var rxPacketBufPool = sync.Pool{
	New: func() any {
		b := make([]byte, pooledPacketSize)
		return &b
	},
}

// RelayAuthProvider supplies a fresh (or force-refreshed) serverURL, JWT accessToken, and selfNodeID for /relay dials.
type RelayAuthProvider func(ctx context.Context, forceRefresh bool) (serverURL string, accessToken string, selfNodeID string, err error)

// RelayAddr is a virtual net.Addr representing a peer reachable through the zero-knowledge WebSocket relay.
// Passing RelayAddr to quic.Transport runs full end-to-end Ed25519 mTLS QUIC over the relay without decryption.
type RelayAddr struct {
	NodeID string
}

func (r RelayAddr) Network() string { return "mesh-relay" }
func (r RelayAddr) String() string  { return "relay://" + r.NodeID }

type rxPacket struct {
	data    []byte
	poolBuf *[]byte
	addr    net.Addr
	oob     [128]byte
	oobLen  uint8
}

func (p *rxPacket) release() {
	if p.poolBuf != nil {
		rxPacketBufPool.Put(p.poolBuf)
		p.poolBuf = nil
	}
}

var auxSocketSeq atomic.Uint64

type auxSocket struct {
	id       uint64
	conn     *net.UDPConn
	owner    *MagicSock
	ipv4Only bool
	closed   chan struct{}
	once     sync.Once
	refs     atomic.Int32
}

func newAuxSocket(conn *net.UDPConn) *auxSocket {
	applyInteractiveUDPSocketOptions(conn)
	a := &auxSocket{
		id:       auxSocketSeq.Add(1),
		conn:     conn,
		ipv4Only: true,
		closed:   make(chan struct{}),
	}
	a.refs.Store(1)
	return a
}

// auxUDPAddr binds a remote UDP endpoint to a specific Birthday-Paradox auxiliary socket so
// quic-go and MagicSock keep primary-socket QUIC paths and aux-socket QUIC paths strictly isolated,
// even when both talk to the exact same remote IP:port during path upgrades or graceful draining.
type auxUDPAddr struct {
	UDP *net.UDPAddr
	aux *auxSocket
}

func (a auxUDPAddr) Network() string { return "udp-aux" }

func (a auxUDPAddr) String() string {
	if a.UDP == nil {
		return ""
	}
	if a.aux == nil {
		return a.UDP.String()
	}
	return fmt.Sprintf("%s#aux%d", a.UDP.String(), a.aux.id)
}

func (a *auxSocket) packetAddr(udp *net.UDPAddr) auxUDPAddr {
	return auxUDPAddr{
		UDP: canonicalizeUDPAddr(udp),
		aux: a,
	}
}

func displayRemoteAddr(addr net.Addr) string {
	if addr == nil {
		return ""
	}
	if nid, ok := extractRelayNodeID(addr); ok {
		return "relay://" + nid
	}
	switch a := addr.(type) {
	case auxUDPAddr:
		if a.UDP != nil {
			return a.UDP.String()
		}
		return ""
	case *auxUDPAddr:
		if a != nil && a.UDP != nil {
			return a.UDP.String()
		}
		return ""
	case *net.UDPAddr:
		if a == nil {
			return ""
		}
		if origZone, _, ok := decodeAuxZone(a.Zone); ok {
			return (&net.UDPAddr{IP: a.IP, Port: a.Port, Zone: origZone}).String()
		}
		return a.String()
	default:
		return addr.String()
	}
}

func auxSocketFromAddr(addr net.Addr) *auxSocket {
	switch a := addr.(type) {
	case auxUDPAddr:
		return a.aux
	case *auxUDPAddr:
		if a != nil {
			return a.aux
		}
	}
	return nil
}

func (m *MagicSock) auxSocketFromAddr(addr net.Addr) *auxSocket {
	if aux := auxSocketFromAddr(addr); aux != nil {
		return aux
	}
	aux, _ := m.resolveAuxFromAddr(addr)
	return aux
}

func (a *auxSocket) retain() bool {
	if a == nil {
		return false
	}
	for {
		cur := a.refs.Load()
		if cur <= 0 {
			return false
		}
		if a.refs.CompareAndSwap(cur, cur+1) {
			return true
		}
	}
}

func (a *auxSocket) release() {
	if a == nil {
		return
	}
	if a.refs.Add(-1) == 0 {
		a.forceClose()
	}
}

func (a *auxSocket) forceClose() {
	if a == nil {
		return
	}
	a.once.Do(func() {
		if a.owner != nil {
			a.owner.unregisterAuxSocket(a.id)
		}
		close(a.closed)
		_ = a.conn.Close()
	})
}

func (a *auxSocket) Close() {
	a.forceClose()
}

type discoWorkItem struct {
	conn *net.UDPConn
	aux  *auxSocket
	src  *net.UDPAddr
	pkt  []byte
}

type peerDirectState struct {
	bestAddr   *net.UDPAddr
	bestTier   int
	lastPong   time.Time
	rttNano    int64
	pinnedAux  *auxSocket
	waiters    []chan *net.UDPAddr
	sentNonces map[[12]byte]int64 // nonce -> sent unix nano
	nonceOrder [][12]byte         // insertion order for age/oldest pruning
}

type wssRelaySession struct {
	conn     *websocket.Conn
	stopCh   chan struct{}
	stopOnce sync.Once
	pongCh   chan []byte
}

func newWSSRelaySession(conn *websocket.Conn) *wssRelaySession {
	return &wssRelaySession{
		conn:   conn,
		stopCh: make(chan struct{}),
		pongCh: make(chan []byte, 4),
	}
}

func (s *wssRelaySession) close() {
	if s == nil {
		return
	}
	s.stopOnce.Do(func() {
		close(s.stopCh)
		if s.conn != nil {
			_ = s.conn.Close()
		}
	})
}

type relayDialCall struct {
	done chan struct{}
	conn *websocket.Conn
	err  error
}

// PeerKeyLookup resolves the expected Ed25519 public key for a known peer NodeID (if present in directory).
type PeerKeyLookup func(nodeID string) (ed25519.PublicKey, bool)

// DirectReadyHook is invoked asynchronously whenever a fresh SMDC PONG confirms a direct UDP path to a peer.
type DirectReadyHook func(nodeID string, addr *net.UDPAddr, rtt time.Duration)

// MagicSock multiplexes RFC 5389 STUN, signed SMDC Disco hole-punching (including Birthday-Paradox aux sockets),
// direct QUIC UDP packets, and encrypted WebSocket Relay datagrams onto a single net.PacketConn for quic.Transport.
type MagicSock struct {
	udpConn   *net.UDPConn
	udp6Conn  *net.UDPConn
	selfIDMu  sync.RWMutex
	selfID    string
	pubKey    ed25519.PublicKey
	privKey   ed25519.PrivateKey
	lookupKey PeerKeyLookup
	onDirect  DirectReadyHook

	incomingCh chan rxPacket
	discoCh    chan discoWorkItem

	stunMu      sync.Mutex
	pendingSTUN map[[12]byte]chan netip.AddrPort

	peerMu       sync.Mutex
	peers        map[string]*peerDirectState
	liveAuxConns map[*auxSocket]int
	auxByIDMu    sync.RWMutex
	auxByID      map[uint64]*auxSocket

	relayMu            sync.Mutex
	relayURL           string
	relayToken         string
	relaySession       *wssRelaySession
	relayGen           uint64
	relayDialCall      *relayDialCall
	relayDialCancel    context.CancelFunc
	relayNextDialAfter time.Time
	relayDialBackoff   time.Duration
	relayDialer        *websocket.Dialer
	relayAuthFn        RelayAuthProvider
	relayWakeCh        chan struct{}
	relayTxCh          chan []byte
	relayConfigured    atomic.Bool
	relayConnected     atomic.Bool
	relayTxDrops       atomic.Int64
	lazyRelayDial      atomic.Bool
	lastRelayRxNs      atomic.Int64
	lastIdleWSSCheckNs atomic.Int64
	regionCfgMu        sync.Mutex
	regionCfgSeq       uint64
	regionCfgPending   *relayRegionConfigReq
	regionCfgRunning   bool
	regionCfgCancel    context.CancelFunc
	udpRelayMu         sync.RWMutex
	udpRelayAddr       *net.UDPAddr
	udpRelayToken      [udpRelayTokenSize]byte
	udpRelayHasToken   bool
	udpRelayRegions    []*udpRelayRegionEndpoint
	homeRelayID        string
	peerRelayHints     map[string]string
	onHomeRelayChanged func(regionID string, rtt time.Duration)
	lastUDPRelayPongNs atomic.Int64
	fragMu             sync.Mutex
	fragAssembler      clientFragReassembler
	fragSeq            atomic.Uint32

	deadlineMu   sync.Mutex
	readDeadline time.Time
	deadlineWake chan struct{}
	readMu       sync.Mutex
	readTimer    *time.Timer

	keepalivePeriod  time.Duration
	bypassTUN        atomic.Bool
	boundIfIdx4      atomic.Int64 // last IP_BOUND_IF / IP_UNICAST_IF applied to udpConn (-1 = never applied)
	boundIfIdx6      atomic.Int64
	udpConnDualStack bool // true when udp4 listen failed and udpConn fell back to dual-stack AF_INET6
	udpConnIPv4Only  bool // cached !udpConnDualStack so WriteTo avoids per-packet LocalAddr() lookups
	dualStackSkipLog sync.Once
	bypassBindMu     sync.Mutex
	bypassGuard4     udpBypassGuard
	bypassGuard6     udpBypassGuard
	closedCh         chan struct{}
	closeOnce        sync.Once
}

func NewMagicSock(udpPort int, selfNodeID string, pub ed25519.PublicKey, priv ed25519.PrivateKey, lookup PeerKeyLookup, onDirect DirectReadyHook) (*MagicSock, error) {
	// Bind native AF_INET (udp4) first so IPv4 LAN/STUN packets never traverse IPv4-mapped AF_INET6 [::]
	// routes (which can fail with EHOSTUNREACH on macOS when FakeIP/TUN proxies manipulate IPv6 routing).
	var udpConn, udp6Conn *net.UDPConn
	var dualStackFallback bool
	udpConn, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4zero, Port: udpPort})
	if err == nil {
		boundPort := udpPort
		if ua, ok := udpConn.LocalAddr().(*net.UDPAddr); ok && ua.Port > 0 {
			boundPort = ua.Port
		}
		if c6, err6 := net.ListenUDP("udp6", &net.UDPAddr{IP: net.IPv6zero, Port: boundPort}); err6 == nil {
			udp6Conn = c6
		} else if udpPort == 0 {
			if c6, err6 := net.ListenUDP("udp6", &net.UDPAddr{IP: net.IPv6zero, Port: 0}); err6 == nil {
				udp6Conn = c6
			}
		}
	} else {
		udpConn, err = net.ListenUDP("udp", &net.UDPAddr{Port: udpPort})
		if err != nil {
			return nil, fmt.Errorf("listen udp port %d: %w", udpPort, err)
		}
		dualStackFallback = true
	}
	applyInteractiveUDPSocketOptions(udpConn)
	applyInteractiveUDPSocketOptions(udp6Conn)
	_ = udpConn.SetReadBuffer(4 * 1024 * 1024)
	_ = udpConn.SetWriteBuffer(4 * 1024 * 1024)
	if udp6Conn != nil {
		_ = udp6Conn.SetReadBuffer(4 * 1024 * 1024)
		_ = udp6Conn.SetWriteBuffer(4 * 1024 * 1024)
	}

	m := &MagicSock{
		udpConn:          udpConn,
		udp6Conn:         udp6Conn,
		udpConnDualStack: dualStackFallback,
		udpConnIPv4Only:  !dualStackFallback,
		selfID:           selfNodeID,
		pubKey:           pub,
		privKey:          priv,
		lookupKey:        lookup,
		onDirect:         onDirect,
		incomingCh:       make(chan rxPacket, 2048),
		discoCh:          make(chan discoWorkItem, discoQueueSize),
		pendingSTUN:      make(map[[12]byte]chan netip.AddrPort),
		peers:            make(map[string]*peerDirectState),
		liveAuxConns:     make(map[*auxSocket]int),
		relayWakeCh:      make(chan struct{}, 1),
		relayTxCh:        make(chan []byte, relayTxQueueSize),
		deadlineWake:     make(chan struct{}, 1),
		keepalivePeriod:  defaultKeepalivePeriod,
		closedCh:         make(chan struct{}),
	}
	m.boundIfIdx4.Store(-1)
	m.boundIfIdx6.Store(-1)
	m.relayDialer = &websocket.Dialer{
		HandshakeTimeout: 8 * time.Second,
		ReadBufferSize:   32 * 1024,
		WriteBufferSize:  32 * 1024,
		NetDialContext: func(ctx context.Context, network, addr string) (net.Conn, error) {
			return dialContextBypassTUN(ctx, network, addr, m.bypassTUN.Load())
		},
	}

	for i := 0; i < discoWorkerCount; i++ {
		go m.discoWorkerLoop()
	}
	go m.readUDPLoop(udpConn, nil)
	if udp6Conn != nil {
		go m.readUDPLoop(udp6Conn, nil)
	}
	go m.keepaliveLoop()
	go m.relayMaintainLoop()
	go m.bypassRefreshLoop()
	return m, nil
}

func (m *MagicSock) SetRelayAuthProvider(fn RelayAuthProvider) {
	m.relayMu.Lock()
	m.relayAuthFn = fn
	m.updateRelayConfiguredLocked()
	m.relayMu.Unlock()
}

// SetBypassTUN enables or disables per-socket physical interface binding (IP_BOUND_IF / IP_UNICAST_IF)
// on MagicSock's UDP and WSS relay transport without touching OS routes or peer shells.
func (m *MagicSock) SetBypassTUN(enabled bool) {
	if !enabled {
		m.bypassGuard4.Reset()
		m.bypassGuard6.Reset()
	}
	m.bypassTUN.Store(enabled)
	m.RefreshBypassTUNBinding()
}

// ResetBypassSuppression clears any active strict_route/firewall circuit breakers unconditionally
// so the next RefreshBypassTUNBinding re-evaluates physical interface pinning.
func (m *MagicSock) ResetBypassSuppression() {
	m.bypassGuard4.Reset()
	m.bypassGuard6.Reset()
}

// ResetBypassSuppressionIfRouteChanged clears an active strict_route/firewall circuit breaker
// only when the bypass-relevant routing topology (physical default NIC set or proxy TUN set)
// actually changed, avoiding repeated P2P drops from Hyper-V/WSL virtual NIC churn.
func (m *MagicSock) ResetBypassSuppressionIfRouteChanged() {
	if !supportsPhysicalInterfaceBind() {
		return
	}
	if !m.bypassGuard4.IsSuppressed() && !m.bypassGuard6.IsSuppressed() {
		return
	}
	snap := getRoutingSnapshot()
	if m.bypassGuard4.ResetIfRouteChanged(routingBypassFamilySignature(snap, false)) {
		log.Printf("netd: magicsock IPv4 TUN bypass suppression reset after routing topology change")
	}
	if m.bypassGuard6.ResetIfRouteChanged(routingBypassFamilySignature(snap, true)) {
		log.Printf("netd: magicsock IPv6 TUN bypass suppression reset after routing topology change")
	}
}

// RefreshBypassTUNBinding re-evaluates IP_BOUND_IF / IP_UNICAST_IF on MagicSock's main UDP sockets:
// pinned to the primary physical NIC while a proxy-style TUN is present (and not suppressed by
// strict_route/firewall fallback), cleared (normal OS routing) otherwise.
// setsockopt is only issued when the chosen interface actually changes.
func (m *MagicSock) RefreshBypassTUNBinding() {
	if !supportsPhysicalInterfaceBind() {
		return
	}
	enabled := m.bypassTUN.Load()
	var snap routingSnapshot
	ifIdx4, ifIdx6 := 0, 0
	var sig4, sig6 string
	if enabled {
		snap = getRoutingSnapshot()
		if !m.bypassGuard4.IsSuppressed() {
			sig4 = routingBypassFamilySignature(snap, false)
			if m.udpConnDualStack {
				m.dualStackSkipLog.Do(func() {
					log.Printf("netd: magicsock using dual-stack fallback UDP socket; skipping IPv4 interface bind")
				})
			} else {
				ifIdx4 = meshUDPBindInterfaceWithSnapshot(snap, false)
			}
		}
		if m.udp6Conn != nil && !m.bypassGuard6.IsSuppressed() {
			sig6 = routingBypassFamilySignature(snap, true)
			ifIdx6 = meshUDPBindInterfaceWithSnapshot(snap, true)
		}
	}

	m.bypassBindMu.Lock()
	if !m.bypassTUN.Load() {
		ifIdx4, ifIdx6 = 0, 0
	} else {
		if m.bypassGuard4.IsSuppressed() {
			ifIdx4 = 0
		} else if sig4 != "" {
			m.bypassGuard4.SetActiveRouteSignature(sig4)
		}
		if m.bypassGuard6.IsSuppressed() {
			ifIdx6 = 0
		} else if sig6 != "" {
			m.bypassGuard6.SetActiveRouteSignature(sig6)
		}
	}
	if !m.udpConnDualStack {
		if prev := m.boundIfIdx4.Swap(int64(ifIdx4)); prev != int64(ifIdx4) {
			setUDPConnBoundInterface(m.udpConn, false, ifIdx4)
		}
	}
	if m.udp6Conn != nil {
		if prev := m.boundIfIdx6.Swap(int64(ifIdx6)); prev != int64(ifIdx6) {
			setUDPConnBoundInterface(m.udp6Conn, true, ifIdx6)
		}
	}
	m.bypassGuard4.OnBindStateChanged(ifIdx4 > 0)
	m.bypassGuard6.OnBindStateChanged(ifIdx6 > 0)
	m.bypassBindMu.Unlock()
}

func (m *MagicSock) tripBypassGuard(isV6 bool, reason string) {
	m.bypassBindMu.Lock()
	if isV6 {
		log.Printf("netd: magicsock IPv6 TUN bypass auto-disabled for %v (%s); falling back to normal OS routing", bypassSuppressDuration, reason)
		if m.udp6Conn != nil {
			if prev := m.boundIfIdx6.Swap(0); prev != 0 {
				setUDPConnBoundInterface(m.udp6Conn, true, 0)
			}
		}
	} else {
		log.Printf("netd: magicsock IPv4 TUN bypass auto-disabled for %v (%s); falling back to normal OS routing", bypassSuppressDuration, reason)
		if !m.udpConnDualStack {
			if prev := m.boundIfIdx4.Swap(0); prev != 0 {
				setUDPConnBoundInterface(m.udpConn, false, 0)
			}
		}
	}
	m.bypassBindMu.Unlock()
	// Trigger an immediate UDP relay re-register over normal OS routing so UDP 3480 recovers promptly.
	go m.sendUDPRelayRegister()
}

// bypassRefreshLoop catches TUN apps being switched on/off without a system network-change event
// (every 10s, keeping macOS netstat frequency low) and detects silent WFP/strict_route UDP
// blackholes while pinned (every 5s).
func (m *MagicSock) bypassRefreshLoop() {
	if !supportsPhysicalInterfaceBind() {
		return
	}
	t := time.NewTicker(5 * time.Second)
	defer t.Stop()
	tickCount := 0
	for {
		select {
		case <-m.closedCh:
			return
		case <-t.C:
			tickCount++
			if trip, reason := m.bypassGuard4.CheckBlackhole(); trip {
				m.tripBypassGuard(false, reason)
			}
			if trip, reason := m.bypassGuard6.CheckBlackhole(); trip {
				m.tripBypassGuard(true, reason)
			}
			if tickCount%2 == 0 && m.bypassTUN.Load() {
				m.RefreshBypassTUNBinding()
			}
		}
	}
}

func (m *MagicSock) SetSelfNodeID(id string) {
	m.selfIDMu.Lock()
	m.selfID = id
	m.selfIDMu.Unlock()
}

func (m *MagicSock) getSelfNodeID() string {
	m.selfIDMu.RLock()
	defer m.selfIDMu.RUnlock()
	return m.selfID
}

func (m *MagicSock) UDPPort() int {
	if ua, ok := m.udpConn.LocalAddr().(*net.UDPAddr); ok {
		return ua.Port
	}
	return 0
}

func (m *MagicSock) UDP6Port() int {
	if m.udp6Conn != nil {
		if ua, ok := m.udp6Conn.LocalAddr().(*net.UDPAddr); ok && ua.Port > 0 {
			return ua.Port
		}
	}
	return m.UDPPort()
}

func (m *MagicSock) LocalAddr() net.Addr {
	return m.udpConn.LocalAddr()
}

// SetReadBuffer & SetWriteBuffer satisfy quic-go's buffer tuning without exposing OOBCapablePacketConn.
func (m *MagicSock) SetReadBuffer(bytes int) error {
	_ = m.udpConn.SetReadBuffer(bytes)
	if m.udp6Conn != nil {
		_ = m.udp6Conn.SetReadBuffer(bytes)
	}
	return nil
}

func (m *MagicSock) SetWriteBuffer(bytes int) error {
	_ = m.udpConn.SetWriteBuffer(bytes)
	if m.udp6Conn != nil {
		_ = m.udp6Conn.SetWriteBuffer(bytes)
	}
	return nil
}

func (m *MagicSock) SetDeadline(t time.Time) error {
	_ = m.SetReadDeadline(t)
	return m.SetWriteDeadline(t)
}

func (m *MagicSock) SetReadDeadline(t time.Time) error {
	m.deadlineMu.Lock()
	m.readDeadline = t
	m.deadlineMu.Unlock()
	select {
	case m.deadlineWake <- struct{}{}:
	default:
	}
	return nil
}

func (m *MagicSock) SetWriteDeadline(t time.Time) error {
	if m.udp6Conn != nil {
		_ = m.udp6Conn.SetWriteDeadline(t)
	}
	return m.udpConn.SetWriteDeadline(t)
}

func (m *MagicSock) Close() error {
	var err error
	m.closeOnce.Do(func() {
		close(m.closedCh)
		m.DisconnectRelay()
		var auxToClose []*auxSocket
		m.peerMu.Lock()
		for _, ps := range m.peers {
			if ps.pinnedAux != nil {
				auxToClose = append(auxToClose, ps.pinnedAux)
				ps.pinnedAux = nil
			}
			for _, w := range ps.waiters {
				close(w)
			}
			ps.waiters = nil
		}
		for aux := range m.liveAuxConns {
			auxToClose = append(auxToClose, aux)
		}
		m.liveAuxConns = make(map[*auxSocket]int)
		m.peerMu.Unlock()
		for _, aux := range auxToClose {
			aux.forceClose()
		}
		if m.udp6Conn != nil {
			_ = m.udp6Conn.Close()
		}
		err = m.udpConn.Close()
	})
	return err
}

func (m *MagicSock) ReadFrom(p []byte) (int, net.Addr, error) {
	m.readMu.Lock()
	pkt, err := m.dequeuePacketLocked()
	m.readMu.Unlock()
	if err != nil {
		return 0, nil, err
	}
	n := copy(p, pkt.data)
	addr := pkt.addr
	pkt.release()
	return n, addr, nil
}

func (m *MagicSock) WriteTo(p []byte, addr net.Addr) (int, error) {
	select {
	case <-m.closedCh:
		return 0, net.ErrClosed
	default:
	}

	if nodeID, ok := extractRelayNodeID(addr); ok {
		if err := m.writeRelayPacket(nodeID, p); err != nil {
			return 0, err
		}
		return len(p), nil
	}
	if aux, realUDP := m.resolveAuxFromAddr(addr); aux != nil || isAuxAddrType(addr) {
		if aux == nil || realUDP == nil {
			return 0, errors.New("invalid aux udp destination")
		}
		return aux.conn.WriteToUDP(p, normalizeUDPAddrForIPv4Socket(aux.ipv4Only, realUDP))
	}
	switch dst := addr.(type) {
	case *net.UDPAddr:
		return m.writePrimaryUDP(p, dst)
	default:
		ua, err := net.ResolveUDPAddr("udp", addr.String())
		if err != nil {
			return 0, fmt.Errorf("unsupported packet addr %T (%s): %w", addr, addr.String(), err)
		}
		return m.writePrimaryUDP(p, ua)
	}
}

func isAuxAddrType(addr net.Addr) bool {
	switch addr.(type) {
	case auxUDPAddr, *auxUDPAddr:
		return true
	default:
		return false
	}
}

func (m *MagicSock) writePrimaryUDP(p []byte, dst *net.UDPAddr) (int, error) {
	return m.writePrimaryUDPTracked(p, dst, false)
}

func (m *MagicSock) writePrimaryUDPTracked(p []byte, dst *net.UDPAddr, isProbe bool) (int, error) {
	if dst == nil {
		return 0, errors.New("nil udp destination")
	}
	var n int
	var err error
	isV4 := len(dst.IP) == net.IPv4len || dst.IP.To4() != nil
	if !isV4 && m.udp6Conn != nil {
		n, err = m.udp6Conn.WriteToUDP(p, dst)
		if m.boundIfIdx6.Load() > 0 {
			if trip, reason := m.bypassGuard6.OnSendResult(dst, err, isProbe); trip {
				m.tripBypassGuard(true, reason)
			}
		}
	} else {
		n, err = m.udpConn.WriteToUDP(p, normalizeUDPAddrForIPv4Socket(m.udpConnIPv4Only, dst))
		if m.boundIfIdx4.Load() > 0 {
			if trip, reason := m.bypassGuard4.OnSendResult(dst, err, isProbe); trip {
				m.tripBypassGuard(false, reason)
			}
		}
	}
	return n, err
}

// normalizeUDPAddrForIPv4Socket avoids per-packet LocalAddr() lookups and *net.UDPAddr heap
// allocations when dst is already a 4-byte IPv4 address destined for an IPv4-only socket.
func normalizeUDPAddrForIPv4Socket(ipv4Only bool, dst *net.UDPAddr) *net.UDPAddr {
	if dst == nil || !ipv4Only {
		return dst
	}
	if len(dst.IP) == net.IPv4len {
		return dst
	}
	if ip4 := dst.IP.To4(); ip4 != nil {
		return &net.UDPAddr{IP: ip4, Port: dst.Port, Zone: dst.Zone}
	}
	return dst
}

// RetainAuxForAddr pins a live/draining QUIC connection's reference to the peer's Birthday aux socket
// (if any) so a subsequent path switch never closes the aux socket underneath active streams.
func (m *MagicSock) RetainAuxForAddr(peerID string, remoteAddr *net.UDPAddr) *auxSocket {
	if remoteAddr == nil {
		return nil
	}
	m.peerMu.Lock()
	defer m.peerMu.Unlock()
	ps, exists := m.peers[peerID]
	if !exists || ps.pinnedAux == nil || ps.bestAddr == nil || !udpAddrEqual(ps.bestAddr, remoteAddr) {
		return nil
	}
	aux := ps.pinnedAux
	if !aux.retain() {
		return nil
	}
	if m.liveAuxConns == nil {
		m.liveAuxConns = make(map[*auxSocket]int)
	}
	m.liveAuxConns[aux]++
	return aux
}

// RetainAuxSocket retains an already-identified aux socket (e.g. an inbound QUIC connection
// accepted on an auxUDPAddr) for the lifetime of that QUIC connection.
func (m *MagicSock) RetainAuxSocket(aux *auxSocket) bool {
	if aux == nil {
		return false
	}
	m.peerMu.Lock()
	defer m.peerMu.Unlock()
	if !aux.retain() {
		return false
	}
	if m.liveAuxConns == nil {
		m.liveAuxConns = make(map[*auxSocket]int)
	}
	m.liveAuxConns[aux]++
	return true
}

// ReleaseAux releases a QUIC connection's reference to an aux socket, closing it once all references drop.
func (m *MagicSock) ReleaseAux(aux *auxSocket) {
	if aux == nil {
		return
	}
	m.peerMu.Lock()
	if count, ok := m.liveAuxConns[aux]; ok {
		if count <= 1 {
			delete(m.liveAuxConns, aux)
		} else {
			m.liveAuxConns[aux] = count - 1
		}
	}
	m.peerMu.Unlock()
	aux.release()
}

// HasActiveAuxSockets reports whether any peer currently pins a Birthday aux socket or any live/draining
// QUIC connection retains one.
func (m *MagicSock) HasActiveAuxSockets() bool {
	m.peerMu.Lock()
	defer m.peerMu.Unlock()
	if len(m.liveAuxConns) > 0 {
		return true
	}
	for _, ps := range m.peers {
		if ps.pinnedAux != nil {
			return true
		}
	}
	return false
}

func (m *MagicSock) discoWorkerLoop() {
	for {
		select {
		case <-m.closedCh:
			return
		case item := <-m.discoCh:
			m.handleDiscoPacket(item.conn, item.aux, item.src, item.pkt)
		}
	}
}

func udpAddrEqual(a, b *net.UDPAddr) bool {
	if a == nil || b == nil || a.Port != b.Port {
		return false
	}
	ipA, okA := netip.AddrFromSlice(a.IP)
	ipB, okB := netip.AddrFromSlice(b.IP)
	if !okA || !okB {
		return a.IP.Equal(b.IP)
	}
	return ipA.Unmap() == ipB.Unmap()
}

func (m *MagicSock) readUDPLoop(conn *net.UDPConn, aux *auxSocket) {
	buf := make([]byte, 65535)
	var oobScratch [128]byte
	for {
		n, oobn, src, err := readConnMsgUDP(conn, buf, oobScratch[:])
		if err != nil {
			select {
			case <-m.closedCh:
				return
			default:
			}
			if aux != nil {
				select {
				case <-aux.closed:
					return
				default:
				}
			}
			if ne, ok := err.(net.Error); ok && ne.Timeout() {
				continue
			}
			if errors.Is(err, net.ErrClosed) {
				return
			}
			// Transient macOS interface/VPN/proxy errors (e.g. ENETDOWN/EHOSTUNREACH)
			// must not permanently kill the UDP receive loop; back off briefly and retry.
			timer := time.NewTimer(100 * time.Millisecond)
			select {
			case <-m.closedCh:
				timer.Stop()
				return
			case <-timer.C:
				continue
			}
		}
		if n == 0 || src == nil {
			continue
		}
		if aux == nil {
			if conn == m.udp6Conn {
				if m.boundIfIdx6.Load() > 0 {
					m.bypassGuard6.OnReceive(src)
				}
			} else if m.boundIfIdx4.Load() > 0 {
				m.bypassGuard4.OnReceive(src)
			}
		}

		// 1. RFC 5389 STUN packet: len >= 20, top 2 bits == 0, magic cookie at [4:8] == 0x2112A442
		if n >= 20 && (buf[0]&0xC0) == 0x00 && binary.BigEndian.Uint32(buf[4:8]) == stunMagicCookie {
			m.handleSTUNPacket(buf[:n])
			continue
		}

		// 2. Signed Disco Hole-Punching Frame: magic "SMDC"
		// Offload Ed25519 Verify/Sign to bounded worker pool so hole-punching bursts NEVER block QUIC RX.
		if n >= 4 && buf[0] == 'S' && buf[1] == 'M' && buf[2] == 'D' && buf[3] == 'C' {
			if n >= discoFixedPrefix+1+ed25519.SignatureSize && n <= 512 {
				pkt := make([]byte, n)
				copy(pkt, buf[:n])
				select {
				case m.discoCh <- discoWorkItem{conn: conn, aux: aux, src: canonicalizeOwnedUDPAddr(src), pkt: pkt}:
				default:
					// Bounded queue saturated by a burst/flood: drop excess Disco probes rather than stalling QUIC RX.
				}
			}
			continue
		}

		// 3. Stateless High-Speed UDP Relay Frame: magic "SMUR"
		if n >= 6 && buf[0] == 'S' && buf[1] == 'M' && buf[2] == 'U' && buf[3] == 'R' && buf[4] == udpRelayVersion {
			m.handleUDPRelayPacket(src, buf[:n])
			continue
		}

		// 4. QUIC packet -> forward to incomingCh using pooled buffer to minimize GC allocations
		var pkt []byte
		var poolBuf *[]byte
		if n <= pooledPacketSize {
			poolBuf = rxPacketBufPool.Get().(*[]byte)
			pkt = (*poolBuf)[:n]
			copy(pkt, buf[:n])
		} else {
			pkt = make([]byte, n)
			copy(pkt, buf[:n])
		}
		normSrc := canonicalizeOwnedUDPAddr(src)
		var pktAddr net.Addr = normSrc
		if aux != nil {
			pktAddr = auxUDPAddr{UDP: normSrc, aux: aux}
		}
		rp := rxPacket{data: pkt, poolBuf: poolBuf, addr: pktAddr}
		if oobn > 0 {
			keepOOB := oobScratch[:oobn]
			if aux != nil || conn == m.udp6Conn {
				keepOOB = filterNonPktInfoOOB(keepOOB)
			}
			if len(keepOOB) > 0 && len(keepOOB) <= len(rp.oob) {
				rp.oobLen = uint8(copy(rp.oob[:], keepOOB))
			}
		}
		select {
		case m.incomingCh <- rp:
		case <-m.closedCh:
			if poolBuf != nil {
				rxPacketBufPool.Put(poolBuf)
			}
			return
		default:
			// Drop if incoming queue is completely saturated
			if poolBuf != nil {
				rxPacketBufPool.Put(poolBuf)
			}
		}
	}
}

// canonicalizeOwnedUDPAddr normalizes a freshly allocated *net.UDPAddr returned by ReadFromUDP
// without a second heap allocation when it is already a plain 4-byte IPv4 address.
func canonicalizeOwnedUDPAddr(src *net.UDPAddr) *net.UDPAddr {
	if src == nil {
		return nil
	}
	if len(src.IP) == net.IPv4len && src.Zone == "" {
		return src
	}
	if ip4 := src.IP.To4(); ip4 != nil {
		src.IP = ip4
		src.Zone = ""
		return src
	}
	return src
}

func canonicalizeUDPAddr(src *net.UDPAddr) *net.UDPAddr {
	if src == nil {
		return nil
	}
	if ip4 := src.IP.To4(); ip4 != nil {
		return &net.UDPAddr{IP: ip4, Port: src.Port}
	}
	ipCopy := make(net.IP, len(src.IP))
	copy(ipCopy, src.IP)
	return &net.UDPAddr{IP: ipCopy, Port: src.Port, Zone: src.Zone}
}

// ============================================================================
// RFC 5389 STUN Client & Dual-Port NAT Classifier
// ============================================================================

// BuildSTUNBindingRequest constructs a 20-byte RFC 5389 STUN Binding Request.
func BuildSTUNBindingRequest(txID [12]byte) []byte {
	pkt := make([]byte, 20)
	binary.BigEndian.PutUint16(pkt[0:2], stunBindingRequest)
	binary.BigEndian.PutUint16(pkt[2:4], 0)
	binary.BigEndian.PutUint32(pkt[4:8], stunMagicCookie)
	copy(pkt[8:20], txID[:])
	return pkt
}

// BuildSTUNBindingResponse constructs an RFC 5389 STUN Binding Success Response with XOR-MAPPED-ADDRESS.
func BuildSTUNBindingResponse(txID [12]byte, mapped netip.AddrPort) []byte {
	addr := mapped.Addr().Unmap()
	var attr []byte
	if addr.Is4() {
		ip4 := addr.As4()
		attr = make([]byte, 4+8)
		binary.BigEndian.PutUint16(attr[0:2], stunAttrXorMappedAddress)
		binary.BigEndian.PutUint16(attr[2:4], 8)
		attr[4] = 0
		attr[5] = 0x01 // IPv4
		binary.BigEndian.PutUint16(attr[6:8], mapped.Port()^uint16(stunMagicCookie>>16))
		var cookieBytes [4]byte
		binary.BigEndian.PutUint32(cookieBytes[:], stunMagicCookie)
		for i := 0; i < 4; i++ {
			attr[8+i] = ip4[i] ^ cookieBytes[i]
		}
	} else {
		ip16 := addr.As16()
		attr = make([]byte, 4+20)
		binary.BigEndian.PutUint16(attr[0:2], stunAttrXorMappedAddress)
		binary.BigEndian.PutUint16(attr[2:4], 20)
		attr[4] = 0
		attr[5] = 0x02 // IPv6
		binary.BigEndian.PutUint16(attr[6:8], mapped.Port()^uint16(stunMagicCookie>>16))
		var mask [16]byte
		binary.BigEndian.PutUint32(mask[0:4], stunMagicCookie)
		copy(mask[4:16], txID[:])
		for i := 0; i < 16; i++ {
			attr[8+i] = ip16[i] ^ mask[i]
		}
	}

	pkt := make([]byte, 20+len(attr))
	binary.BigEndian.PutUint16(pkt[0:2], stunBindingResponse)
	binary.BigEndian.PutUint16(pkt[2:4], uint16(len(attr)))
	binary.BigEndian.PutUint32(pkt[4:8], stunMagicCookie)
	copy(pkt[8:20], txID[:])
	copy(pkt[20:], attr)
	return pkt
}

// ParseSTUNBindingResponse extracts the transaction ID and XOR-MAPPED-ADDRESS / MAPPED-ADDRESS from a STUN response.
func ParseSTUNBindingResponse(pkt []byte) ([12]byte, netip.AddrPort, error) {
	var txID [12]byte
	if len(pkt) < 20 {
		return txID, netip.AddrPort{}, errors.New("stun packet too short")
	}
	msgType := binary.BigEndian.Uint16(pkt[0:2])
	msgLen := int(binary.BigEndian.Uint16(pkt[2:4]))
	cookie := binary.BigEndian.Uint32(pkt[4:8])
	if cookie != stunMagicCookie || msgType != stunBindingResponse {
		return txID, netip.AddrPort{}, errors.New("not a STUN binding success response")
	}
	copy(txID[:], pkt[8:20])
	end := 20 + msgLen
	if end > len(pkt) {
		end = len(pkt)
	}

	var fallback netip.AddrPort
	offset := 20
	for offset+4 <= end {
		attrType := binary.BigEndian.Uint16(pkt[offset : offset+2])
		attrLen := int(binary.BigEndian.Uint16(pkt[offset+2 : offset+4]))
		valStart := offset + 4
		valEnd := valStart + attrLen
		if valEnd > end {
			break
		}
		val := pkt[valStart:valEnd]
		switch attrType {
		case stunAttrXorMappedAddress:
			if ap, ok := parseXorMapped(val, txID); ok {
				return txID, ap, nil
			}
		case stunAttrMappedAddress:
			if ap, ok := parsePlainMapped(val); ok {
				fallback = ap
			}
		}
		padded := (attrLen + 3) &^ 3
		offset = valStart + padded
	}
	if fallback.IsValid() {
		return txID, fallback, nil
	}
	return txID, netip.AddrPort{}, errors.New("missing mapped address in STUN response")
}

func parseXorMapped(val []byte, txID [12]byte) (netip.AddrPort, bool) {
	if len(val) < 8 {
		return netip.AddrPort{}, false
	}
	family := val[1]
	port := binary.BigEndian.Uint16(val[2:4]) ^ uint16(stunMagicCookie>>16)
	switch family {
	case 0x01:
		var cookieBytes [4]byte
		binary.BigEndian.PutUint32(cookieBytes[:], stunMagicCookie)
		var ip4 [4]byte
		for i := 0; i < 4; i++ {
			ip4[i] = val[4+i] ^ cookieBytes[i]
		}
		return netip.AddrPortFrom(netip.AddrFrom4(ip4), port), true
	case 0x02:
		if len(val) < 20 {
			return netip.AddrPort{}, false
		}
		var mask [16]byte
		binary.BigEndian.PutUint32(mask[0:4], stunMagicCookie)
		copy(mask[4:16], txID[:])
		var ip16 [16]byte
		for i := 0; i < 16; i++ {
			ip16[i] = val[4+i] ^ mask[i]
		}
		return netip.AddrPortFrom(netip.AddrFrom16(ip16), port), true
	default:
		return netip.AddrPort{}, false
	}
}

func parsePlainMapped(val []byte) (netip.AddrPort, bool) {
	if len(val) < 8 {
		return netip.AddrPort{}, false
	}
	family := val[1]
	port := binary.BigEndian.Uint16(val[2:4])
	switch family {
	case 0x01:
		var ip4 [4]byte
		copy(ip4[:], val[4:8])
		return netip.AddrPortFrom(netip.AddrFrom4(ip4), port), true
	case 0x02:
		if len(val) < 20 {
			return netip.AddrPort{}, false
		}
		var ip16 [16]byte
		copy(ip16[:], val[4:20])
		return netip.AddrPortFrom(netip.AddrFrom16(ip16), port), true
	default:
		return netip.AddrPort{}, false
	}
}

func (m *MagicSock) handleSTUNPacket(pkt []byte) {
	txID, mapped, err := ParseSTUNBindingResponse(pkt)
	if err != nil {
		return
	}
	m.stunMu.Lock()
	ch, ok := m.pendingSTUN[txID]
	if ok {
		delete(m.pendingSTUN, txID)
	}
	m.stunMu.Unlock()
	if ok {
		select {
		case ch <- mapped:
		default:
		}
	}
}

func (m *MagicSock) querySTUNOnceNetwork(ctx context.Context, network, serverAddr string, trackBypassProbe bool) (netip.AddrPort, error) {
	ua, err := resolveUDPAddrBypassTUN(ctx, network, serverAddr, m.bypassTUN.Load())
	if err != nil {
		return netip.AddrPort{}, err
	}
	var txID [12]byte
	if _, err := rand.Read(txID[:]); err != nil {
		return netip.AddrPort{}, err
	}
	ch := make(chan netip.AddrPort, 1)
	m.stunMu.Lock()
	m.pendingSTUN[txID] = ch
	m.stunMu.Unlock()
	defer func() {
		m.stunMu.Lock()
		delete(m.pendingSTUN, txID)
		m.stunMu.Unlock()
	}()

	req := BuildSTUNBindingRequest(txID)
	for attempt := 0; attempt < 2; attempt++ {
		if network == "udp6" && m.udp6Conn == nil {
			return netip.AddrPort{}, errors.New("ipv6 udp socket unavailable")
		}
		if _, err := m.writePrimaryUDPTracked(req, ua, trackBypassProbe); err != nil {
			return netip.AddrPort{}, err
		}
		wait := 450 * time.Millisecond
		timer := time.NewTimer(wait)
		select {
		case mapped := <-ch:
			timer.Stop()
			return mapped, nil
		case <-ctx.Done():
			timer.Stop()
			return netip.AddrPort{}, ctx.Err()
		case <-timer.C:
		}
	}
	return netip.AddrPort{}, errors.New("stun query timed out")
}

func (m *MagicSock) querySTUNOnce(ctx context.Context, serverAddr string) (netip.AddrPort, error) {
	return m.querySTUNOnceNetwork(ctx, "udp4", serverAddr, true)
}

// ClassifyDualSTUN classifies NAT behavior from dual-port or dual-IP STUN responses.
func ClassifyDualSTUN(mapped1, mapped2 netip.AddrPort, hasPublicIPv6 bool) (proto.NATType, int) {
	if mapped1.IsValid() && mapped2.IsValid() {
		a1 := mapped1.Addr().Unmap()
		a2 := mapped2.Addr().Unmap()
		if a1 == a2 {
			delta := int(mapped2.Port()) - int(mapped1.Port())
			absDelta := delta
			if absDelta < 0 {
				absDelta = -absDelta
			}
			if delta == 0 {
				return proto.NATEasyCone, 0
			}
			if absDelta >= 1 && absDelta <= 16 {
				return proto.NATSequentialSymmetric, delta
			}
		}
		return proto.NATHardSymmetric, 0
	}
	if mapped1.IsValid() || mapped2.IsValid() {
		return proto.NATEasyCone, 0
	}
	if hasPublicIPv6 {
		return proto.NATPublicOrIPv6, 0
	}
	return proto.NATUnknown, 0
}

var virtualIfPrefixes = []string{
	"lo", "utun", "tun", "tap", "ppp", "ipsec", "awdl", "llw", "bridge", "docker", "veth", "br-", "virbr", "gif", "stf", "anpi", "wg", "tailscale", "feth", "vboxnet", "vmnet",
	"vethernet", "vbox", "zerotier", "wintun", "wireguard", "isatap", "teredo",
}

var virtualIfSubstrings = []string{
	"vethernet",
	"wsl",
	"default switch",
	"loopback",
	"npcap",
	"vmware",
	"vmnet",
	"virtualbox",
	"vbox",
	"tailscale",
	"zerotier",
	"hyper-v",
	"wintun",
	"wireguard",
	"isatap",
	"teredo",
	"docker",
	"bluetooth",
	"virtual adapter",
	"pseudo-interface",
	"wan miniport",
	"clash",
	"mihomo",
	"flclash",
	"sing-box",
	"singbox",
	"nekoray",
	"nekobox",
	"hiddify",
	"v2ray",
}

func isVirtualInterfaceName(name string) bool {
	lower := strings.ToLower(strings.TrimSpace(name))
	if lower == "" {
		return false
	}
	for _, pfx := range virtualIfPrefixes {
		if strings.HasPrefix(lower, pfx) {
			return true
		}
	}
	for _, sub := range virtualIfSubstrings {
		if strings.Contains(lower, sub) {
			return true
		}
	}
	return false
}

// DiscoverLocalInterfaces enumerates non-loopback, non-virtual physical interface IPs and CIDRs.
func DiscoverLocalInterfaces(udpPort int) (candidates []proto.CandidateEndpoint, lanSubnets []string, hasPublicIPv6 bool) {
	return DiscoverLocalInterfacesDualPort(udpPort, udpPort)
}

// DiscoverLocalInterfacesDualPort enumerates physical interfaces using separate bound ports for IPv4 and IPv6.
func DiscoverLocalInterfacesDualPort(udp4Port, udp6Port int) (candidates []proto.CandidateEndpoint, lanSubnets []string, hasPublicIPv6 bool) {
	ifaces, err := net.Interfaces()
	if err != nil {
		return nil, nil, false
	}
	seenCandidate := make(map[string]bool)
	seenSubnet := make(map[string]bool)
	port4Str := strconv.Itoa(udp4Port)
	if udp6Port <= 0 {
		udp6Port = udp4Port
	}
	port6Str := strconv.Itoa(udp6Port)

	for _, iface := range ifaces {
		if iface.Flags&net.FlagUp == 0 || iface.Flags&net.FlagLoopback != 0 {
			continue
		}
		if isPlatformVirtualInterface(iface) {
			continue
		}
		addrs, err := iface.Addrs()
		if err != nil {
			continue
		}
		for _, rawAddr := range addrs {
			ipNet, ok := rawAddr.(*net.IPNet)
			if !ok || ipNet.IP == nil {
				continue
			}
			addr, ok := netip.AddrFromSlice(ipNet.IP)
			if !ok {
				continue
			}
			addr = addr.Unmap()
			if !addr.IsValid() || addr.IsLoopback() || addr.IsUnspecified() || addr.IsMulticast() || addr.IsLinkLocalUnicast() || addr.IsLinkLocalMulticast() {
				continue
			}
			ones, bits := ipNet.Mask.Size()
			if addr.Is4() && bits == 32 && ones > 0 {
				ep := net.JoinHostPort(addr.String(), port4Str)
				if !seenCandidate[ep] {
					seenCandidate[ep] = true
					candidates = append(candidates, proto.CandidateEndpoint{
						Addr: ep,
						Kind: "lan",
					})
				}
				pfx := netip.PrefixFrom(addr, ones).Masked().String()
				if !seenSubnet[pfx] {
					seenSubnet[pfx] = true
					lanSubnets = append(lanSubnets, pfx)
				}
			} else if addr.Is6() && addr.IsPrivate() {
				// RFC 4193 IPv6 Unique Local Address (fc00::/7) — Tier-0 LAN candidate & subnet
				ep := net.JoinHostPort(addr.String(), port6Str)
				if !seenCandidate[ep] {
					seenCandidate[ep] = true
					candidates = append(candidates, proto.CandidateEndpoint{
						Addr: ep,
						Kind: "lan",
					})
				}
				if bits == 128 && ones > 0 {
					pfx := netip.PrefixFrom(addr, ones).Masked().String()
					if !seenSubnet[pfx] {
						seenSubnet[pfx] = true
						lanSubnets = append(lanSubnets, pfx)
					}
				}
			} else if addr.Is6() && !addr.IsPrivate() {
				hasPublicIPv6 = true
				ep := net.JoinHostPort(addr.String(), port6Str)
				if !seenCandidate[ep] {
					seenCandidate[ep] = true
					candidates = append(candidates, proto.CandidateEndpoint{
						Addr: ep,
						Kind: "ipv6",
					})
				}
			}
		}
	}
	return candidates, lanSubnets, hasPublicIPv6
}

func isLoopbackSTUNAddr(addr string) bool {
	host, _, err := net.SplitHostPort(strings.TrimSpace(addr))
	if err != nil {
		return false
	}
	h := strings.ToLower(strings.Trim(host, "[]"))
	if h == "localhost" {
		return true
	}
	if ip, perr := netip.ParseAddr(h); perr == nil {
		return ip.IsLoopback()
	}
	return false
}

// ProbeNAT queries both STUN ports on the server and combines public STUN, IPv6, and physical LAN candidates.
func (m *MagicSock) ProbeNAT(ctx context.Context, stunAddr1, stunAddr2 string) (proto.NATType, []proto.CandidateEndpoint, []string) {
	return m.ProbeNATWithOptions(ctx, stunAddr1, stunAddr2, NATProbeOptions{})
}

// selectDualSTUNSamples picks the best (sampleA, sampleB) pair for dual-IP NAT classification
// and the most authoritative external stun4 endpoint to advertise.
//   - Prefers true dual-IP pairs (our signaling server + a secondary-IP public STUN reply) so
//     Destination-IP-Dependent Symmetric NATs (e.g. carrier CGNAT) are classified accurately.
//   - When multiple public STUN servers reply, if ANY secondary-IP server confirms the exact same
//     mapping as our server STUN, pairs them so a single proxied/anomalous third-party STUN
//     server never falsely flips a genuine easy_cone node to hard_symmetric.
//   - Prefers our own signaling server's observation for the advertised stun4 endpoint so a
//     proxied overseas public STUN server never poisons our peer-facing IP:port.
func selectDualSTUNSamples(mapped1, mapped2 netip.AddrPort, pubMapped []netip.AddrPort) (sampleA, sampleB, advertised netip.AddrPort) {
	var validPub []netip.AddrPort
	for _, ap := range pubMapped {
		if ap.IsValid() {
			validPub = append(validPub, ap)
		}
	}

	serverPrimary := mapped1
	if !serverPrimary.IsValid() {
		serverPrimary = mapped2
	}

	switch {
	case mapped1.IsValid():
		advertised = mapped1
	case mapped2.IsValid():
		advertised = mapped2
	case len(validPub) > 0:
		advertised = validPub[0]
	}

	if serverPrimary.IsValid() && len(validPub) > 0 {
		for _, p := range validPub {
			if p == serverPrimary {
				return serverPrimary, p, advertised
			}
		}
		return serverPrimary, validPub[0], advertised
	}
	if mapped1.IsValid() && mapped2.IsValid() {
		return mapped1, mapped2, mapped2
	}
	if len(validPub) >= 2 {
		for i := 0; i < len(validPub); i++ {
			for j := i + 1; j < len(validPub); j++ {
				if validPub[i] == validPub[j] {
					return validPub[i], validPub[j], advertised
				}
			}
		}
		return validPub[0], validPub[1], advertised
	}
	if serverPrimary.IsValid() {
		return serverPrimary, netip.AddrPort{}, advertised
	}
	if len(validPub) == 1 {
		return validPub[0], netip.AddrPort{}, advertised
	}
	return netip.AddrPort{}, netip.AddrPort{}, netip.AddrPort{}
}

// ProbeNATWithOptions runs concurrent server STUN + optional secondary-IP public STUN + IPv6 STUN + router UPnP/NAT-PMP endpoint injection.
func (m *MagicSock) ProbeNATWithOptions(ctx context.Context, stunAddr1, stunAddr2 string, opts NATProbeOptions) (proto.NATType, []proto.CandidateEndpoint, []string) {
	candidates, lanSubnets, hasPublicIPv6 := DiscoverLocalInterfacesDualPort(m.UDPPort(), m.UDP6Port())

	// Query server STUN1, server STUN2, and (when enabled & non-loopback) up to 3 secondary-IP public STUN servers concurrently.
	var (
		mapped1, mapped2 netip.AddrPort
		pubMapped        []netip.AddrPort
		mapped6          netip.AddrPort
		wg               sync.WaitGroup
	)
	if stunAddr1 != "" {
		wg.Add(1)
		go func() {
			defer wg.Done()
			if ap, err := m.querySTUNOnce(ctx, stunAddr1); err == nil {
				mapped1 = ap
			}
		}()
	}
	if stunAddr2 != "" {
		wg.Add(1)
		go func() {
			defer wg.Done()
			if ap, err := m.querySTUNOnce(ctx, stunAddr2); err == nil {
				mapped2 = ap
			}
		}()
	}

	allowPublic := opts.EnablePublicSTUN && !isLoopbackSTUNAddr(stunAddr1) && !isLoopbackSTUNAddr(stunAddr2)
	if allowPublic {
		pubServers := opts.PublicSTUNServers
		if len(pubServers) == 0 {
			pubServers = DefaultPublicSTUNServers
		}
		const maxPublicSTUNProbes = 3
		cleanPub := make([]string, 0, maxPublicSTUNProbes)
		for _, raw := range pubServers {
			if s := strings.TrimSpace(raw); s != "" {
				cleanPub = append(cleanPub, s)
				if len(cleanPub) >= maxPublicSTUNProbes {
					break
				}
			}
		}
		pubMapped = make([]netip.AddrPort, len(cleanPub))
		for i, s := range cleanPub {
			wg.Add(1)
			go func(idx int, srv string) {
				defer wg.Done()
				pctx, cancel := context.WithTimeout(ctx, 1400*time.Millisecond)
				defer cancel()
				// Best-effort third-party public STUN probes must NOT trigger bypassGuard blackhole suppression!
				if ap, err := m.querySTUNOnceNetwork(pctx, "udp4", srv, false); err == nil {
					pubMapped[idx] = ap
				}
			}(i, s)
		}
		// Optional IPv6 STUN check when we have an IPv6 socket and public IPv6 address
		if m.udp6Conn != nil && hasPublicIPv6 {
			s6 := stunAddr1
			if s6 == "" && len(cleanPub) > 0 {
				s6 = cleanPub[0]
			}
			if s6 != "" {
				wg.Add(1)
				go func() {
					defer wg.Done()
					pctx, cancel := context.WithTimeout(ctx, 900*time.Millisecond)
					defer cancel()
					if ap, err := m.querySTUNOnceNetwork(pctx, "udp6", s6, false); err == nil && ap.Addr().Is6() && !ap.Addr().IsPrivate() {
						mapped6 = ap
					}
				}()
			}
		}
	}
	wg.Wait()

	sampleA, sampleB, chosenMapped := selectDualSTUNSamples(mapped1, mapped2, pubMapped)
	natType, stride := ClassifyDualSTUN(sampleA, sampleB, hasPublicIPv6)
	// Also compare mapped1 vs mapped2 if dual-IP returned hard_symmetric with a clean small stride on same server
	if natType == proto.NATHardSymmetric && mapped1.IsValid() && mapped2.IsValid() {
		if nt2, s2 := ClassifyDualSTUN(mapped1, mapped2, hasPublicIPv6); nt2 == proto.NATSequentialSymmetric && s2 != 0 {
			natType, stride = nt2, s2
			chosenMapped = mapped2
		}
	}

	addUniqueCandidate := func(ep proto.CandidateEndpoint) {
		for _, c := range candidates {
			if c.Addr == ep.Addr {
				return
			}
		}
		candidates = append(candidates, ep)
	}

	// Inject UPnP / NAT-PMP / PCP router port-mapped endpoint (highest WAN direct reliability)
	if opts.MappedEndpoint.IsValid() {
		addUniqueCandidate(proto.CandidateEndpoint{
			Addr: opts.MappedEndpoint.String(),
			Kind: "upnp",
		})
		if opts.MappedIsGlobal {
			// A globally routable static UDP router port forward behaves like Endpoint-Independent (Easy Cone / Public)
			// for inbound peers, unlocking direct punching even behind restrictive NATs!
			if natType == proto.NATUnknown || natType == proto.NATHardSymmetric || natType == proto.NATSequentialSymmetric {
				natType = proto.NATEasyCone
				stride = 0
			}
		}
	}

	if mapped6.IsValid() {
		addUniqueCandidate(proto.CandidateEndpoint{
			Addr: mapped6.String(),
			Kind: "stun6",
		})
	}

	if chosenMapped.IsValid() {
		addUniqueCandidate(proto.CandidateEndpoint{
			Addr:   chosenMapped.String(),
			Kind:   "stun4",
			Stride: stride,
		})
	}
	return natType, candidates, lanSubnets
}

// ============================================================================
// Signed Disco ("SMDC") Hole-Punching + Birthday-Paradox Prober + Keepalive
// ============================================================================

func (m *MagicSock) buildDiscoPacket(msgType byte, nonce [12]byte, tsNano int64) []byte {
	selfID := m.getSelfNodeID()
	idBytes := []byte(selfID)
	bodyLen := discoFixedPrefix + len(idBytes)
	pkt := make([]byte, bodyLen+ed25519.SignatureSize)
	copy(pkt[0:4], discoMagic)
	pkt[4] = discoVersion
	pkt[5] = msgType
	copy(pkt[6:18], nonce[:])
	binary.BigEndian.PutUint64(pkt[18:26], uint64(tsNano))
	copy(pkt[26:58], m.pubKey)
	copy(pkt[58:bodyLen], idBytes)
	sig := ed25519.Sign(m.privKey, pkt[:bodyLen])
	copy(pkt[bodyLen:], sig)
	return pkt
}

func parseDiscoHeader(pkt []byte) (msgType byte, nonce [12]byte, tsNano int64, senderPub ed25519.PublicKey, senderID string, bodyLen int, err error) {
	if len(pkt) < discoFixedPrefix+1+ed25519.SignatureSize || len(pkt) > 512 {
		return 0, nonce, 0, nil, "", 0, errors.New("invalid disco packet size")
	}
	if pkt[0] != 'S' || pkt[1] != 'M' || pkt[2] != 'D' || pkt[3] != 'C' || pkt[4] != discoVersion {
		return 0, nonce, 0, nil, "", 0, errors.New("invalid disco header")
	}
	msgType = pkt[5]
	if msgType != discoTypePing && msgType != discoTypePong {
		return 0, nonce, 0, nil, "", 0, errors.New("unknown disco type")
	}
	bodyLen = len(pkt) - ed25519.SignatureSize
	copy(nonce[:], pkt[6:18])
	tsNano = int64(binary.BigEndian.Uint64(pkt[18:26]))
	senderPub = ed25519.PublicKey(pkt[26:58])
	senderID = string(pkt[58:bodyLen])
	return msgType, nonce, tsNano, senderPub, senderID, bodyLen, nil
}

func parseDiscoPacket(pkt []byte) (msgType byte, nonce [12]byte, tsNano int64, senderPub ed25519.PublicKey, senderID string, err error) {
	var bodyLen int
	msgType, nonce, tsNano, senderPub, senderID, bodyLen, err = parseDiscoHeader(pkt)
	if err != nil {
		return 0, nonce, 0, nil, "", err
	}
	pub := make([]byte, ed25519.PublicKeySize)
	copy(pub, senderPub)
	if !ed25519.Verify(ed25519.PublicKey(pub), pkt[:bodyLen], pkt[bodyLen:]) {
		return 0, nonce, 0, nil, "", errors.New("disco signature invalid")
	}
	return msgType, nonce, tsNano, ed25519.PublicKey(pub), senderID, nil
}

func (m *MagicSock) handleDiscoPacket(rxConn *net.UDPConn, aux *auxSocket, src *net.UDPAddr, pkt []byte) {
	msgType, nonce, tsNano, senderPub, senderID, bodyLen, err := parseDiscoHeader(pkt)
	if err != nil || senderID == "" || senderID == m.getSelfNodeID() {
		return
	}
	// Freshness window: reject replayed frames older than 5 minutes before spending CPU on Ed25519.
	now := time.Now()
	skew := now.UnixNano() - tsNano
	if skew < 0 {
		skew = -skew
	}
	if skew > int64(5*time.Minute) {
		return
	}

	// Strictly verify senderID is an authorized peer in our directory and matches its registered Ed25519 public key
	// BEFORE running Ed25519 verification so spoofed/unknown UDP floods spend zero verification CPU!
	verifyKey := senderPub
	if m.lookupKey != nil {
		expectedPub, ok := m.lookupKey(senderID)
		if !ok || len(expectedPub) != ed25519.PublicKeySize || subtle.ConstantTimeCompare(senderPub, expectedPub) != 1 {
			return
		}
		verifyKey = expectedPub
	}
	if !ed25519.Verify(verifyKey, pkt[:bodyLen], pkt[bodyLen:]) {
		return
	}

	normSrc := canonicalizeUDPAddr(src)
	rxIPv4Only := (aux != nil && aux.ipv4Only) || (aux == nil && rxConn == m.udpConn && m.udpConnIPv4Only)
	dstNorm := normalizeUDPAddrForIPv4Socket(rxIPv4Only, normSrc)

	switch msgType {
	case discoTypePing:
		pong := m.buildDiscoPacket(discoTypePong, nonce, now.UnixNano())
		_, _ = rxConn.WriteToUDP(pong, dstNorm)
		// Learn peer's live NAT-translated UDP source and, if we do not yet have a fresh
		// verified PONG on our side, immediately fire a reverse PING back to normSrc so
		// our own WaitDirectAddr resolves in 1x peer RTT even when peer's NAT translated its port!
		needReversePing := m.recordLearnedAddr(senderID, normSrc, aux, false, nonce, now)
		if needReversePing {
			revNonce := m.registerSentNonce(senderID)
			revPing := m.buildDiscoPacket(discoTypePing, revNonce, now.UnixNano())
			_, _ = rxConn.WriteToUDP(revPing, dstNorm)
		}
	case discoTypePong:
		_ = m.recordLearnedAddr(senderID, normSrc, aux, true, nonce, now)
	}
}

// udpAddrTier ranks direct UDP path quality: 0 = LAN/local, 1 = global IPv6, 2 = WAN IPv4.
func udpAddrTier(addr *net.UDPAddr) int {
	if addr == nil {
		return 3
	}
	ip, ok := netip.AddrFromSlice(addr.IP)
	if !ok {
		return 2
	}
	ip = ip.Unmap()
	if ip.IsLoopback() || ip.IsPrivate() || ip.IsLinkLocalUnicast() {
		return 0
	}
	if ip.Is6() {
		return 1
	}
	return 2
}

func shouldPreferDirectCandidate(curAddr *net.UDPAddr, curTier int, curRTT int64, curAux *auxSocket, curLastPong time.Time, newAddr *net.UDPAddr, newTier int, newRTT int64, newAux *auxSocket, now time.Time) bool {
	if curAddr == nil || curLastPong.IsZero() || now.Sub(curLastPong) > 10*time.Second {
		return true
	}
	if udpAddrEqual(curAddr, newAddr) && (newAux == nil || curAux == newAux) {
		return true
	}
	// Primary socket generally beats an auxiliary birthday socket unless the primary path is a worse tier AND much slower.
	if curAux != nil && newAux == nil {
		if newTier <= curTier || curRTT <= 0 || (newRTT > 0 && newRTT <= curRTT) {
			return true
		}
		return false
	}
	if curAux == nil && newAux != nil {
		return false
	}
	// Never let a slower WAN hairpin overwrite a fast LAN/local path!
	if newTier < curTier {
		// Better tier (e.g., LAN < IPv6 < WAN IPv4): prefer unless drastically slower.
		if newTier == 0 && (newRTT <= 0 || newRTT <= int64(50*time.Millisecond) || curRTT <= 0 || newRTT <= curRTT*2) {
			return true
		}
		if curRTT <= 0 || newRTT <= 0 || newRTT <= curRTT*3/2 {
			return true
		}
		return false
	}
	if newTier > curTier {
		// Worse tier (e.g., WAN IPv4 vs LAN): only switch if current tier is somehow drastically slower (>3x AND >30ms worse).
		if curRTT > 0 && newRTT > 0 && newRTT*3 < curRTT && (curRTT-newRTT) > int64(30*time.Millisecond) {
			return true
		}
		return false
	}
	// Same tier: switch only if clearly faster (25% RTT hysteresis prevents route flapping).
	if newRTT > 0 && (curRTT <= 0 || newRTT < curRTT*3/4) {
		return true
	}
	return false
}

func (m *MagicSock) recordLearnedAddr(peerID string, addr *net.UDPAddr, aux *auxSocket, isPong bool, nonce [12]byte, now time.Time) (needReversePing bool) {
	var notifyWaiters []chan *net.UDPAddr
	var chosenAddr *net.UDPAddr
	var chosenRTT time.Duration
	var bestUpdated bool
	var rtt time.Duration
	var releasedAux *auxSocket

	newTier := udpAddrTier(addr)

	m.peerMu.Lock()
	ps := m.ensurePeerStateLocked(peerID)
	if isPong {
		if sentAt, ok := ps.sentNonces[nonce]; ok {
			rtt = time.Duration(now.UnixNano() - sentAt)
			if rtt < 0 {
				rtt = 0
			}
			delete(ps.sentNonces, nonce)
		}
		if shouldPreferDirectCandidate(ps.bestAddr, ps.bestTier, ps.rttNano, ps.pinnedAux, ps.lastPong, addr, newTier, int64(rtt), aux, now) {
			canAdopt := true
			if aux != nil && aux != ps.pinnedAux {
				// Retain the aux socket BEFORE installing it; if the Birthday probe loop already closed it, ignore.
				canAdopt = aux.retain()
			}
			if canAdopt {
				if ps.pinnedAux != nil && ps.pinnedAux != aux {
					// Release our pin reference safely outside peerMu; if a live/draining QUIC conn still
					// holds a ref via RetainAuxForAddr, the socket stays open until that QUIC conn closes!
					releasedAux = ps.pinnedAux
				}
				ps.pinnedAux = aux
				ps.bestAddr = addr
				ps.bestTier = newTier
				if rtt > 0 || ps.rttNano == 0 {
					ps.rttNano = int64(rtt)
				}
				ps.lastPong = now
				bestUpdated = true
			}
		} else if udpAddrEqual(ps.bestAddr, addr) {
			if rtt > 0 {
				ps.rttNano = int64(rtt)
			}
			ps.lastPong = now
			bestUpdated = true
		}
		chosenAddr = ps.bestAddr
		chosenRTT = time.Duration(ps.rttNano)
		notifyWaiters = ps.waiters
		ps.waiters = nil
	} else {
		if ps.bestAddr == nil || ps.lastPong.IsZero() || now.Sub(ps.lastPong) > 10*time.Second {
			if aux == nil || ps.pinnedAux == nil {
				ps.bestAddr = addr
				ps.bestTier = newTier
			}
		}
		if ps.lastPong.IsZero() || now.Sub(ps.lastPong) > 3*time.Second || len(ps.waiters) > 0 || newTier < ps.bestTier {
			needReversePing = true
		}
	}
	m.peerMu.Unlock()

	if releasedAux != nil {
		releasedAux.release()
	}

	if isPong && chosenAddr != nil {
		for _, w := range notifyWaiters {
			select {
			case w <- chosenAddr:
			default:
			}
			close(w)
		}
		if bestUpdated && m.onDirect != nil {
			go m.onDirect(peerID, chosenAddr, chosenRTT)
		}
	}
	return needReversePing
}

func (m *MagicSock) learnedCandidateAddr(peerID string) *net.UDPAddr {
	m.peerMu.Lock()
	defer m.peerMu.Unlock()
	if ps, ok := m.peers[peerID]; ok && ps.bestAddr != nil {
		return canonicalizeUDPAddr(ps.bestAddr)
	}
	return nil
}

func (m *MagicSock) ensurePeerStateLocked(peerID string) *peerDirectState {
	ps, ok := m.peers[peerID]
	if !ok {
		ps = &peerDirectState{
			sentNonces: make(map[[12]byte]int64),
		}
		m.peers[peerID] = ps
	}
	return ps
}

func (m *MagicSock) registerSentNonce(peerID string) [12]byte {
	var nonce [12]byte
	_, _ = rand.Read(nonce[:])
	now := time.Now().UnixNano()
	m.peerMu.Lock()
	ps := m.ensurePeerStateLocked(peerID)
	pruneSentNoncesLocked(ps, now)
	ps.sentNonces[nonce] = now
	ps.nonceOrder = append(ps.nonceOrder, nonce)
	m.peerMu.Unlock()
	return nonce
}

// pruneSentNoncesLocked bounds per-peer in-flight Disco nonces to sentNonceMaxEntries (1024)
// by expiring stale entries (>15s) first and then evicting only the oldest entries if still full,
// so Birthday/Sequential bursts never wipe fresh LAN/STUN/UPnP nonces or zero out RTT.
func pruneSentNoncesLocked(ps *peerDirectState, nowNano int64) {
	if len(ps.sentNonces) < sentNonceMaxEntries && len(ps.nonceOrder) < sentNonceMaxEntries*2 {
		return
	}
	cutoff := nowNano - int64(sentNonceMaxAge)
	for k, ts := range ps.sentNonces {
		if ts < cutoff {
			delete(ps.sentNonces, k)
		}
	}
	kept := ps.nonceOrder[:0]
	for _, k := range ps.nonceOrder {
		if _, ok := ps.sentNonces[k]; ok {
			kept = append(kept, k)
		}
	}
	ps.nonceOrder = kept

	targetCap := sentNonceMaxEntries * 3 / 4
	for len(ps.sentNonces) >= sentNonceMaxEntries && len(ps.nonceOrder) > 0 {
		oldest := ps.nonceOrder[0]
		ps.nonceOrder = ps.nonceOrder[1:]
		delete(ps.sentNonces, oldest)
		if len(ps.sentNonces) <= targetCap {
			break
		}
	}
	if len(ps.sentNonces) >= sentNonceMaxEntries {
		for k := range ps.sentNonces {
			delete(ps.sentNonces, k)
			if len(ps.sentNonces) <= targetCap {
				break
			}
		}
	}
}

// VerifiedUDPPath returns a peer's best verified direct UDP path along with RTT, freshness timestamp, and aux usage.
func (m *MagicSock) VerifiedUDPPath(peerID string, maxAge time.Duration) (addr *net.UDPAddr, rtt time.Duration, lastPong time.Time, usesAux bool, ok bool) {
	if maxAge <= 0 {
		maxAge = directPathFreshDuration
	}
	m.peerMu.Lock()
	defer m.peerMu.Unlock()
	ps, exists := m.peers[peerID]
	if !exists || ps.bestAddr == nil || ps.lastPong.IsZero() {
		return nil, 0, time.Time{}, false, false
	}
	if time.Since(ps.lastPong) > maxAge {
		return nil, 0, time.Time{}, false, false
	}
	return ps.bestAddr, time.Duration(ps.rttNano), ps.lastPong, ps.pinnedAux != nil, true
}

// VerifiedUDPAddr returns a peer's direct UDP address if a verified SMDC PONG was received within maxAge.
func (m *MagicSock) VerifiedUDPAddr(peerID string, maxAge time.Duration) (*net.UDPAddr, time.Duration, bool) {
	addr, rtt, _, _, ok := m.VerifiedUDPPath(peerID, maxAge)
	return addr, rtt, ok
}

// InvalidatePeerDirect clears a peer's cached direct UDP address when a direct QUIC dial fails.
func (m *MagicSock) InvalidatePeerDirect(peerID string) {
	var releasedAux *auxSocket
	m.peerMu.Lock()
	if ps, ok := m.peers[peerID]; ok {
		if ps.pinnedAux != nil {
			releasedAux = ps.pinnedAux
			ps.pinnedAux = nil
		}
		ps.bestAddr = nil
		ps.lastPong = time.Time{}
	}
	m.peerMu.Unlock()
	if releasedAux != nil {
		releasedAux.release()
	}
}

// WaitDirectAddr waits until a verified SMDC PONG arrives for peerID or ctx expires.
func (m *MagicSock) WaitDirectAddr(ctx context.Context, peerID string) (*net.UDPAddr, error) {
	if addr, _, ok := m.VerifiedUDPAddr(peerID, directPathFreshDuration); ok {
		return addr, nil
	}
	waitCh := make(chan *net.UDPAddr, 1)
	m.peerMu.Lock()
	ps := m.ensurePeerStateLocked(peerID)
	if ps.bestAddr != nil && !ps.lastPong.IsZero() && time.Since(ps.lastPong) <= directPathFreshDuration {
		addr := ps.bestAddr
		m.peerMu.Unlock()
		return addr, nil
	}
	ps.waiters = append(ps.waiters, waitCh)
	m.peerMu.Unlock()

	select {
	case addr, ok := <-waitCh:
		if !ok || addr == nil {
			return nil, errors.New("magic socket closed while waiting for direct punch")
		}
		return addr, nil
	case <-ctx.Done():
		return nil, ctx.Err()
	case <-m.closedCh:
		return nil, net.ErrClosed
	}
}

func isConeLikeNAT(nat proto.NATType) bool {
	return nat == proto.NATEasyCone || nat == proto.NATPublicOrIPv6 || nat == proto.NATSequentialSymmetric
}

// StartPunch sends signed SMDC PING bursts to peer's LAN, IPv6, UPnP, and STUN endpoints (including expanded Stride predictions),
// and launches paced Birthday-Paradox probes concurrently without blocking fast static candidates.
func (m *MagicSock) StartPunch(ctx context.Context, selfNAT proto.NATType, peer proto.NodeInfo) {
	if peer.ID == "" || peer.ID == m.getSelfNodeID() {
		return
	}
	staticTargets, stunTargets := expandPunchTargets(peer.Endpoints, peer.NATType)
	if learned := m.learnedCandidateAddr(peer.ID); learned != nil {
		already := false
		for _, t := range staticTargets {
			if udpAddrEqual(t, learned) {
				already = true
				break
			}
		}
		if !already {
			staticTargets = append([]*net.UDPAddr{learned}, staticTargets...)
		}
	}
	if len(staticTargets) == 0 {
		return
	}

	// Fast static candidates (lan, ipv6, stun6, upnp, stun4, sequential stride) always punch
	// immediately on their own loop without waiting behind 256 paced Birthday port-spread sleeps.
	go m.runStaticPunchLoop(ctx, peer.ID, staticTargets)

	// Birthday-Paradox traversal when one side is hard_symmetric and the other is easy_cone / public_or_ipv6 / sequential.
	if len(stunTargets) > 0 {
		if selfNAT == proto.NATHardSymmetric && isConeLikeNAT(peer.NATType) {
			go m.runBirthdayAuxProbes(ctx, peer.ID, stunTargets[0])
		} else if isConeLikeNAT(selfNAT) && peer.NATType == proto.NATHardSymmetric {
			go m.runBirthdaySpreadProbes(ctx, peer.ID, stunTargets[0])
		}
	}
}

func (m *MagicSock) sleepWithCancel(ctx context.Context, d time.Duration) bool {
	if d <= 0 {
		return true
	}
	timer := time.NewTimer(d)
	select {
	case <-ctx.Done():
		timer.Stop()
		return false
	case <-m.closedCh:
		timer.Stop()
		return false
	case <-timer.C:
		return true
	}
}

func (m *MagicSock) runStaticPunchLoop(ctx context.Context, peerID string, targets []*net.UDPAddr) {
	const maxRounds = 6
	for round := 0; round < maxRounds; round++ {
		if round > 0 {
			if addr, _, ok := m.VerifiedUDPAddr(peerID, 5*time.Second); ok {
				tier := udpAddrTier(addr)
				// Always emit round 0 on an explicit StartPunch/punch_start so a peer that
				// lost its direct mapping still receives an inbound PING (triggering reverse-PING),
				// then stop immediately on round >= 1 once Tier-0/Tier-1/Tier-2 is verified.
				if tier == 0 || (tier == 1 && round >= 1) || round >= 2 {
					return
				}
			}
		}
		for _, dst := range targets {
			select {
			case <-ctx.Done():
				return
			case <-m.closedCh:
				return
			default:
			}
			nonce := m.registerSentNonce(peerID)
			ping := m.buildDiscoPacket(discoTypePing, nonce, time.Now().UnixNano())
			_, _ = m.writePrimaryUDP(ping, dst)
		}
		if learned := m.learnedCandidateAddr(peerID); learned != nil {
			inStatic := false
			for _, dst := range targets {
				if udpAddrEqual(dst, learned) {
					inStatic = true
					break
				}
			}
			if !inStatic {
				nonce := m.registerSentNonce(peerID)
				ping := m.buildDiscoPacket(discoTypePing, nonce, time.Now().UnixNano())
				_, _ = m.writePrimaryUDP(ping, learned)
			}
		}
		waitDur := 90 * time.Millisecond
		if round >= 4 {
			waitDur = 180 * time.Millisecond
		}
		if !m.sleepWithCancel(ctx, waitDur) {
			return
		}
	}
}

func (m *MagicSock) runBirthdaySpreadProbes(ctx context.Context, peerID string, base *net.UDPAddr) {
	spread := generateSmartPortSpread(base, birthdayConeSpreadCount)
	if len(spread) == 0 {
		return
	}
	const maxRounds = 10
	for round := 0; round < maxRounds; round++ {
		if _, _, ok := m.VerifiedUDPAddr(peerID, 5*time.Second); ok {
			return
		}
		for idx, dst := range spread {
			select {
			case <-ctx.Done():
				return
			case <-m.closedCh:
				return
			default:
			}
			nonce := m.registerSentNonce(peerID)
			ping := m.buildDiscoPacket(discoTypePing, nonce, time.Now().UnixNano())
			_, _ = m.writePrimaryUDP(ping, dst)
			// Gently pace large birthday spreads (every 32 packets pause 4ms) and halt immediately if verified.
			if idx > 0 && idx%32 == 0 {
				if _, _, ok := m.VerifiedUDPAddr(peerID, 5*time.Second); ok {
					return
				}
				if !m.sleepWithCancel(ctx, 4*time.Millisecond) {
					return
				}
			}
		}
		waitDur := 90 * time.Millisecond
		if round >= 4 {
			waitDur = 180 * time.Millisecond
		}
		if !m.sleepWithCancel(ctx, waitDur) {
			return
		}
	}
}

func endpointKindPriority(kind string) int {
	switch kind {
	case "lan":
		return 0
	case "ipv6":
		return 1
	case "stun6":
		return 2
	case "upnp":
		return 3
	case "stun4":
		return 4
	default:
		return 5
	}
}

func expandPunchTargets(endpoints []proto.CandidateEndpoint, peerNAT proto.NATType) (all []*net.UDPAddr, stunBase []*net.UDPAddr) {
	ordered := append([]proto.CandidateEndpoint(nil), endpoints...)
	sort.SliceStable(ordered, func(i, j int) bool {
		return endpointKindPriority(ordered[i].Kind) < endpointKindPriority(ordered[j].Kind)
	})

	seen := make(map[string]bool)
	addAddr := func(ua *net.UDPAddr) {
		if ua == nil || ua.Port <= 0 || ua.Port > 65535 {
			return
		}
		norm := canonicalizeUDPAddr(ua)
		key := norm.String()
		if !seen[key] {
			seen[key] = true
			all = append(all, norm)
		}
	}

	for _, ep := range ordered {
		ua, err := net.ResolveUDPAddr("udp", ep.Addr)
		if err != nil || ua == nil {
			continue
		}
		addAddr(ua)
		if ep.Kind == "upnp" {
			stunBase = append(stunBase, canonicalizeUDPAddr(ua))
		}
		if ep.Kind == "stun4" {
			stunBase = append(stunBase, canonicalizeUDPAddr(ua))
			stride := ep.Stride
			if stride == 0 && peerNAT == proto.NATSequentialSymmetric {
				stride = 1
			}
			if stride != 0 {
				// Probe forward up to +32*stride and backward up to -8*stride around observed STUN port.
				for k := 1; k <= 32; k++ {
					nextPort := ua.Port + k*stride
					if nextPort > 1024 && nextPort <= 65535 {
						addAddr(&net.UDPAddr{IP: ua.IP, Port: nextPort, Zone: ua.Zone})
					}
				}
				for k := 1; k <= 8; k++ {
					prevPort := ua.Port - k*stride
					if prevPort > 1024 && prevPort <= 65535 {
						addAddr(&net.UDPAddr{IP: ua.IP, Port: prevPort, Zone: ua.Zone})
					}
				}
			}
		}
	}
	return all, stunBase
}

func generateSmartPortSpread(base *net.UDPAddr, count int) []*net.UDPAddr {
	if base == nil || count <= 0 {
		return nil
	}
	seen := make(map[int]bool, count+1)
	seen[base.Port] = true
	out := make([]*net.UDPAddr, 0, count)

	// 1. Dense ±48 neighborhood around observed STUN port (catches noisy sequential / multi-flow NATs).
	for d := 1; d <= 48 && len(out) < count; d++ {
		if p := base.Port + d; p > 1024 && p <= 65535 && !seen[p] {
			seen[p] = true
			out = append(out, &net.UDPAddr{IP: base.IP, Port: p, Zone: base.Zone})
		}
		if len(out) < count {
			if p := base.Port - d; p > 1024 && p <= 65535 && !seen[p] {
				seen[p] = true
				out = append(out, &net.UDPAddr{IP: base.IP, Port: p, Zone: base.Zone})
			}
		}
	}

	// 2. Determine biased ephemeral port range based on peer's observed STUN port.
	ephemMin, ephemMax := 1024, 65535
	if base.Port >= 49152 {
		ephemMin, ephemMax = 49152, 65535
	} else if base.Port >= 32768 && base.Port <= 60999 {
		ephemMin, ephemMax = 32768, 60999
	}

	attempts := 0
	for len(out) < count && attempts < count*4 {
		attempts++
		var port int
		if attempts%10 < 7 && ephemMax > ephemMin {
			n, err := rand.Int(rand.Reader, big.NewInt(int64(ephemMax-ephemMin+1)))
			if err != nil {
				continue
			}
			port = ephemMin + int(n.Int64())
		} else {
			n, err := rand.Int(rand.Reader, big.NewInt(64511))
			if err != nil {
				continue
			}
			port = 1024 + int(n.Int64())
		}
		if !seen[port] {
			seen[port] = true
			out = append(out, &net.UDPAddr{IP: base.IP, Port: port, Zone: base.Zone})
		}
	}
	return out
}

func (m *MagicSock) runBirthdayAuxProbes(ctx context.Context, peerID string, target *net.UDPAddr) {
	if target == nil {
		return
	}
	auxList := make([]*auxSocket, 0, birthdayAuxSocketCount)
	defer func() {
		// Release the probe loop's reference on every aux socket; any socket promoted to pinnedAux
		// (or retained by a live QUIC connection) keeps refcount > 0 and stays alive safely!
		for _, a := range auxList {
			a.release()
		}
	}()

	// Open auxiliary sockets in paced batches of 16 so consumer router conntrack tables don't drop bursts.
	const batchSize = 16
	targetNorm := normalizeUDPAddrForIPv4Socket(true, target)
	for i := 0; i < birthdayAuxSocketCount; i++ {
		if _, _, ok := m.VerifiedUDPAddr(peerID, 5*time.Second); ok {
			return
		}
		select {
		case <-ctx.Done():
			return
		case <-m.closedCh:
			return
		default:
		}
		c, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4zero, Port: 0})
		if err != nil {
			continue
		}
		applyInteractiveUDPSocketOptions(c)
		if m.bypassTUN.Load() && target != nil {
			if tip, ok := netip.AddrFromSlice(target.IP); ok {
				if ifIdx := bypassInterfaceFor(tip.Unmap()); ifIdx > 0 {
					setUDPConnBoundInterface(c, false, ifIdx)
				}
			}
		}
		aux := newAuxSocket(c)
		aux.owner = m
		m.registerAuxSocket(aux)
		auxList = append(auxList, aux)
		go m.readUDPLoop(c, aux)

		nonce := m.registerSentNonce(peerID)
		ping := m.buildDiscoPacket(discoTypePing, nonce, time.Now().UnixNano())
		_, _ = c.WriteToUDP(ping, targetNorm)

		if i > 0 && i%batchSize == 0 {
			if !m.sleepWithCancel(ctx, 15*time.Millisecond) {
				return
			}
		}
	}

	// Re-send synchronized PING waves across all opened aux sockets so they overlap with the Cone peer's spread rounds.
	for wave := 0; wave < 3; wave++ {
		if !m.sleepWithCancel(ctx, 650*time.Millisecond) {
			return
		}
		if _, _, ok := m.VerifiedUDPAddr(peerID, 5*time.Second); ok {
			return
		}
		for idx, aux := range auxList {
			nonce := m.registerSentNonce(peerID)
			ping := m.buildDiscoPacket(discoTypePing, nonce, time.Now().UnixNano())
			_, _ = aux.conn.WriteToUDP(ping, targetNorm)
			if idx > 0 && idx%32 == 0 {
				if _, _, ok := m.VerifiedUDPAddr(peerID, 5*time.Second); ok {
					return
				}
				if !m.sleepWithCancel(ctx, 5*time.Millisecond) {
					return
				}
			}
		}
	}

	// Final short dwell for late PONGs
	deadline := time.NewTimer(800 * time.Millisecond)
	defer deadline.Stop()
	ticker := time.NewTicker(80 * time.Millisecond)
	defer ticker.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-m.closedCh:
			return
		case <-deadline.C:
			return
		case <-ticker.C:
			if _, _, ok := m.VerifiedUDPAddr(peerID, 5*time.Second); ok {
				return
			}
		}
	}
}

func (m *MagicSock) keepaliveLoop() {
	ticker := time.NewTicker(m.keepalivePeriod)
	defer ticker.Stop()
	for {
		select {
		case <-m.closedCh:
			return
		case <-ticker.C:
			m.sendKeepalives()
		}
	}
}

func (m *MagicSock) sendKeepalives() {
	type target struct {
		peerID string
		addr   *net.UDPAddr
		aux    *auxSocket
	}
	var list []target
	m.peerMu.Lock()
	for pid, ps := range m.peers {
		if ps.bestAddr != nil && !ps.lastPong.IsZero() && time.Since(ps.lastPong) < 5*time.Minute {
			var aux *auxSocket
			if ps.pinnedAux != nil && ps.pinnedAux.retain() {
				aux = ps.pinnedAux
			}
			list = append(list, target{peerID: pid, addr: ps.bestAddr, aux: aux})
		}
	}
	m.peerMu.Unlock()

	for _, t := range list {
		nonce := m.registerSentNonce(t.peerID)
		ping := m.buildDiscoPacket(discoTypePing, nonce, time.Now().UnixNano())
		if t.aux != nil {
			_, _ = t.aux.conn.WriteToUDP(ping, normalizeUDPAddrForIPv4Socket(t.aux.ipv4Only, t.addr))
			t.aux.release()
		} else {
			_, _ = m.writePrimaryUDP(ping, t.addr)
		}
	}
	m.sendUDPRelayRegister()
}

// ============================================================================
// Stateless High-Speed UDP Relay ("SMUR") with Seamless WSS /relay Fallback
// ============================================================================

// ConfigureUDPRelay sets the server's stateless UDP relay endpoint & HMAC token received via /ws/signal.
func (m *MagicSock) ConfigureUDPRelay(serverURL string, port int, tokenB64 string) {
	if port <= 0 || strings.TrimSpace(tokenB64) == "" || strings.TrimSpace(serverURL) == "" {
		m.clearUDPRelay()
		return
	}
	m.ConfigureRelayRegions(serverURL, port, tokenB64, nil)
}

func (m *MagicSock) clearUDPRelayLocked() {
	m.udpRelayAddr = nil
	m.udpRelayHasToken = false
	m.udpRelayRegions = nil
	m.homeRelayID = ""
	m.lastUDPRelayPongNs.Store(0)
}

func (m *MagicSock) clearUDPRelay() {
	m.regionCfgMu.Lock()
	m.regionCfgSeq++
	m.regionCfgPending = nil
	if m.regionCfgCancel != nil {
		m.regionCfgCancel()
	}
	m.udpRelayMu.Lock()
	m.clearUDPRelayLocked()
	m.udpRelayMu.Unlock()
	m.regionCfgMu.Unlock()
}

// IsUDPRelayActive reports whether stateless UDP relay is configured and acknowledged a PONG recently.
func (m *MagicSock) IsUDPRelayActive() bool {
	nowNs := time.Now().UnixNano()
	cutoff := nowNs - int64(udpRelayFreshWindow)

	m.udpRelayMu.RLock()
	for _, r := range m.udpRelayRegions {
		if r.hasToken && r.udpAddr != nil && atomic.LoadInt64(&r.lastPongNs) >= cutoff {
			m.udpRelayMu.RUnlock()
			return true
		}
	}
	configured := m.udpRelayAddr != nil && m.udpRelayHasToken
	m.udpRelayMu.RUnlock()
	if !configured {
		return false
	}
	last := m.lastUDPRelayPongNs.Load()
	return last >= cutoff
}

func (m *MagicSock) sendUDPRelayRegister() {
	selfID := m.getSelfNodeID()
	if selfID == "" || len(selfID) > relayHeaderSize {
		return
	}
	type probeTarget struct {
		addr       *net.UDPAddr
		tok        [udpRelayTokenSize]byte
		confirmCap uint16
		sendPadded bool
	}
	var targets []probeTarget

	nowNs := time.Now().UnixNano()
	const probeWaveTimeoutNs = int64(10 * time.Second)
	m.udpRelayMu.Lock()
	if len(m.udpRelayRegions) > 0 {
		for _, r := range m.udpRelayRegions {
			if r.hasToken && r.udpAddr != nil {
				if r.lastProbeSentNs > 0 && nowNs-r.lastProbeSentNs > probeWaveTimeoutNs {
					if r.pendingPaddedRegs > 0 {
						r.pmtuProbesMissed++
						if r.pmtuProbesMissed >= udpRelayPMTUConfirmMissedLimit && atomic.LoadInt32(&r.pmtuCap) > udpRelayMaxInnerPayload {
							atomic.StoreInt32(&r.pmtuCap, udpRelayMaxInnerPayload)
							r.pmtuV2 = false
						}
					}
					r.pendingSmallRegs = 0
					r.pendingPaddedRegs = 0
				}
				r.lastProbeSentNs = nowNs
				r.pendingSmallRegs++
				sendPadded := r.pendingPaddedRegs == 0
				if sendPadded {
					r.pendingPaddedRegs++
				}
				var confirmCap uint16
				if r.pmtuV2 && r.pmtuProbesMissed == 0 {
					if c := atomic.LoadInt32(&r.pmtuCap); c > udpRelayMaxInnerPayload && c <= udpRelayMaxSinglePacketPayload {
						confirmCap = uint16(c)
					}
				}
				targets = append(targets, probeTarget{
					addr:       r.udpAddr,
					tok:        r.token,
					confirmCap: confirmCap,
					sendPadded: sendPadded,
				})
			}
		}
	} else if m.udpRelayAddr != nil && m.udpRelayHasToken {
		targets = append(targets, probeTarget{addr: m.udpRelayAddr, tok: m.udpRelayToken})
	}
	m.udpRelayMu.Unlock()

	const baseRegLen = 6 + relayHeaderSize + udpRelayTokenSize
	const clientDataHdrLen = 6 + relayHeaderSize*2 + udpRelayTokenSize
	for _, t := range targets {
		if t.confirmCap > 0 {
			m.sendUDPRelayPMTUConfirm(selfID, t.addr, t.tok, t.confirmCap)
		} else {
			var pkt [baseRegLen]byte
			copy(pkt[0:4], udpRelayMagic)
			pkt[4] = udpRelayVersion
			pkt[5] = udpRelayTypeRegister
			copy(pkt[6:6+relayHeaderSize], selfID)
			copy(pkt[6+relayHeaderSize:], t.tok[:])
			_, _ = m.writePrimaryUDPTracked(pkt[:], t.addr, true)
		}
		if t.sendPadded {
			var probe [clientDataHdrLen + udpRelayProbedInnerPayload]byte
			copy(probe[0:4], udpRelayMagic)
			probe[4] = udpRelayVersion
			probe[5] = udpRelayTypeRegister
			copy(probe[6:6+relayHeaderSize], selfID)
			copy(probe[6+relayHeaderSize:baseRegLen], t.tok[:])
			copy(probe[baseRegLen:baseRegLen+4], udpRelayPMTUTag)
			binary.BigEndian.PutUint16(probe[baseRegLen+4:baseRegLen+6], udpRelayProbedInnerPayload)
			probe[baseRegLen+6] = udpRelayPMTUFlagProbe
			_, _ = m.writePrimaryUDPTracked(probe[:], t.addr, true)
		}
	}
}

func (m *MagicSock) sendUDPRelayPMTUConfirm(selfID string, addr *net.UDPAddr, tok [udpRelayTokenSize]byte, capVal uint16) {
	if selfID == "" || len(selfID) > relayHeaderSize || addr == nil {
		return
	}
	const baseRegLen = 6 + relayHeaderSize + udpRelayTokenSize
	var pkt [baseRegLen + udpRelayPMTUHeaderLen]byte
	copy(pkt[0:4], udpRelayMagic)
	pkt[4] = udpRelayVersion
	pkt[5] = udpRelayTypeRegister
	copy(pkt[6:6+relayHeaderSize], selfID)
	copy(pkt[6+relayHeaderSize:baseRegLen], tok[:])
	copy(pkt[baseRegLen:baseRegLen+4], udpRelayPMTUTag)
	binary.BigEndian.PutUint16(pkt[baseRegLen+4:baseRegLen+6], capVal)
	pkt[baseRegLen+6] = udpRelayPMTUFlagConfirm
	_, _ = m.writePrimaryUDPTracked(pkt[:], addr, true)
}

func (m *MagicSock) handleUDPRelayPacket(src *net.UDPAddr, pkt []byte) {
	if len(pkt) < 6 {
		return
	}
	normSrc := canonicalizeOwnedUDPAddr(src)
	now := time.Now()
	nowNs := now.UnixNano()
	pktType := pkt[5]
	if pktType != udpRelayTypePong && pktType != udpRelayTypeData && pktType != udpRelayTypeServerFrag {
		return
	}
	isPong := pktType == udpRelayTypePong

	var homeChangedID string
	var homeChangedRTT time.Duration
	var homeChangedFn func(string, time.Duration)
	type pmtuConfirm struct {
		addr *net.UDPAddr
		tok  [udpRelayTokenSize]byte
		cap  uint16
	}
	var confirms []pmtuConfirm
	matched := false

	if !isPong {
		// Fast hot path for DATA/FRAG: RLock + coalesced atomic timestamp updates only (no exclusive lock or region re-pick).
		const livenessCoalesceNs = int64(100 * time.Millisecond)
		m.udpRelayMu.RLock()
		for _, r := range m.udpRelayRegions {
			if r.udpAddr != nil && udpAddrEqual(r.udpAddr, normSrc) {
				matched = true
				prev := atomic.LoadInt64(&r.lastPongNs)
				if prev == 0 || nowNs-prev >= livenessCoalesceNs || nowNs < prev {
					atomic.StoreInt64(&r.lastPongNs, nowNs)
				}
			}
		}
		if !matched && m.udpRelayAddr != nil && udpAddrEqual(m.udpRelayAddr, normSrc) {
			matched = true
		}
		m.udpRelayMu.RUnlock()
		if !matched {
			return
		}
		if prev := m.lastUDPRelayPongNs.Load(); prev == 0 || nowNs-prev >= livenessCoalesceNs || nowNs < prev {
			m.lastUDPRelayPongNs.Store(nowNs)
		}
		if m.relayConnected.Load() {
			lastChk := m.lastIdleWSSCheckNs.Load()
			if nowNs-lastChk >= int64(time.Second) && m.lastIdleWSSCheckNs.CompareAndSwap(lastChk, nowNs) {
				m.closeIdleWSSRelayIfUDPActive(nowNs)
			}
		}
	} else {
		var pmtuPongCap int
		const serverDataHdrLen = 6 + relayHeaderSize
		if len(pkt) >= 20 && pkt[14] == 'P' && pkt[15] == 'M' && pkt[16] == 'T' && pkt[17] == 'U' {
			c := int(binary.BigEndian.Uint16(pkt[18:20]))
			if c >= udpRelayMaxInnerPayload && c <= udpRelayMaxSinglePacketPayload && len(pkt) >= serverDataHdrLen+c {
				pmtuPongCap = c
			}
		}
		var pongServerTs uint64
		if len(pkt) >= 14 {
			pongServerTs = binary.BigEndian.Uint64(pkt[6:14])
		}
		const v1ProbeAckWindowNs = int64(2 * time.Second)

		var pruneStickyIDs map[string]struct{}
		m.udpRelayMu.Lock()
		for _, r := range m.udpRelayRegions {
			if r.udpAddr != nil && udpAddrEqual(r.udpAddr, normSrc) {
				matched = true
				atomic.StoreInt64(&r.lastPongNs, nowNs)
				if pmtuPongCap > 0 {
					r.pendingPaddedRegs = 0
					r.pmtuProbesMissed = 0
					r.pmtuV2 = true
					prevCap := int(atomic.LoadInt32(&r.pmtuCap))
					atomic.StoreInt32(&r.pmtuCap, int32(pmtuPongCap))
					if pmtuPongCap > udpRelayMaxInnerPayload && prevCap != pmtuPongCap {
						r.pendingSmallRegs++
						confirms = append(confirms, pmtuConfirm{addr: r.udpAddr, tok: r.token, cap: uint16(pmtuPongCap)})
					}
				} else {
					if r.pendingSmallRegs > 0 && r.lastProbeSentNs > 0 && nowNs >= r.lastProbeSentNs {
						rtt := nowNs - r.lastProbeSentNs
						if rtt <= 0 {
							rtt = 1
						}
						r.rttNs = rtt
					}
					distinctTs := pongServerTs != 0 && pongServerTs != r.lastPongServerTs
					if r.pendingSmallRegs > 0 {
						r.pendingSmallRegs--
						if pongServerTs != 0 {
							r.lastPongServerTs = pongServerTs
						}
					} else if r.pendingPaddedRegs > 0 && !r.pmtuV2 && distinctTs && nowNs-r.lastProbeSentNs <= v1ProbeAckWindowNs {
						// Backwards-compatible v1 server replied to our padded REGISTER probe with a distinct 14B PONG.
						r.pendingPaddedRegs--
						r.pmtuProbesMissed = 0
						r.lastPongServerTs = pongServerTs
						atomic.StoreInt32(&r.pmtuCap, udpRelayProbedInnerPayload)
					} else if r.lastProbeSentNs > 0 && nowNs >= r.lastProbeSentNs && r.rttNs == 0 {
						rtt := nowNs - r.lastProbeSentNs
						if rtt <= 0 {
							rtt = 1
						}
						r.rttNs = rtt
					}
				}
				if !r.sticky {
					if pruneStickyIDs == nil {
						pruneStickyIDs = make(map[string]struct{}, 1)
					}
					pruneStickyIDs[r.id] = struct{}{}
				}
			}
		}
		if len(pruneStickyIDs) > 0 {
			kept := m.udpRelayRegions[:0]
			for _, r := range m.udpRelayRegions {
				if r.sticky {
					if _, drop := pruneStickyIDs[r.id]; drop {
						continue
					}
				}
				kept = append(kept, r)
			}
			m.udpRelayRegions = kept
		}
		if !matched && m.udpRelayAddr != nil && udpAddrEqual(m.udpRelayAddr, normSrc) {
			matched = true
		}
		if matched && len(m.udpRelayRegions) > 0 {
			if best := pickBestUDPRelayRegionLocked(m.udpRelayRegions, m.homeRelayID, nowNs); best != nil {
				prevHome := m.homeRelayID
				m.homeRelayID = best.id
				m.udpRelayAddr = best.udpAddr
				m.udpRelayToken = best.token
				m.udpRelayHasToken = best.hasToken
				if best.id != "" && best.id != prevHome && m.onHomeRelayChanged != nil {
					homeChangedID = best.id
					homeChangedRTT = time.Duration(best.rttNs)
					homeChangedFn = m.onHomeRelayChanged
				}
			}
		}
		m.udpRelayMu.Unlock()

		if !matched {
			return
		}
		m.lastUDPRelayPongNs.Store(nowNs)
		if len(confirms) > 0 {
			selfID := m.getSelfNodeID()
			for _, c := range confirms {
				m.sendUDPRelayPMTUConfirm(selfID, c.addr, c.tok, c.cap)
			}
		}
		if homeChangedFn != nil {
			go homeChangedFn(homeChangedID, homeChangedRTT)
		}
		// Once stateless SMUR UDP is healthy, close any idle WSS /relay fallback socket to save battery/FDs.
		m.closeIdleWSSRelayIfUDPActive(nowNs)
		return
	}

	switch pktType {
	case udpRelayTypeData:
		if len(pkt) <= 6+relayHeaderSize {
			return
		}
		srcNodeID := strings.TrimRight(string(pkt[6:6+relayHeaderSize]), "\x00 ")
		if srcNodeID == "" || srcNodeID == m.getSelfNodeID() {
			return
		}
		m.deliverIncomingRelayPayload(srcNodeID, pkt[6+relayHeaderSize:])

	case udpRelayTypeServerFrag:
		const hdrLen = 6 + relayHeaderSize + 4
		if len(pkt) <= hdrLen {
			return
		}
		srcNodeID := strings.TrimRight(string(pkt[6:6+relayHeaderSize]), "\x00 ")
		if srcNodeID == "" || srcNodeID == m.getSelfNodeID() {
			return
		}
		msgID := binary.BigEndian.Uint16(pkt[6+relayHeaderSize : 6+relayHeaderSize+2])
		fragIdx := pkt[6+relayHeaderSize+2]
		fragCnt := pkt[6+relayHeaderSize+3]
		m.fragMu.Lock()
		full, poolBuf := m.fragAssembler.pushWithPool(srcNodeID, msgID, fragIdx, fragCnt, pkt[hdrLen:], now, true)
		m.fragMu.Unlock()
		if len(full) > 0 {
			m.deliverIncomingRelayOwned(srcNodeID, full, poolBuf)
		}
	}
}

func (m *MagicSock) deliverIncomingRelayOwned(srcNodeID string, payload []byte, poolBuf *[]byte) {
	select {
	case m.incomingCh <- rxPacket{data: payload, poolBuf: poolBuf, addr: RelayAddr{NodeID: srcNodeID}}:
	case <-m.closedCh:
		if poolBuf != nil {
			rxPacketBufPool.Put(poolBuf)
		}
	default:
		if poolBuf != nil {
			rxPacketBufPool.Put(poolBuf)
		}
	}
}

func (m *MagicSock) deliverIncomingRelayPayload(srcNodeID string, raw []byte) {
	payloadLen := len(raw)
	var payload []byte
	var poolBuf *[]byte
	if payloadLen <= pooledPacketSize {
		poolBuf = rxPacketBufPool.Get().(*[]byte)
		payload = (*poolBuf)[:payloadLen]
		copy(payload, raw)
	} else {
		payload = make([]byte, payloadLen)
		copy(payload, raw)
	}
	m.deliverIncomingRelayOwned(srcNodeID, payload, poolBuf)
}

func (m *MagicSock) writeUDPRelayPacket(destNodeID string, payload []byte) bool {
	selfID := m.getSelfNodeID()
	if selfID == "" || len(selfID) > relayHeaderSize || len(destNodeID) == 0 || len(destNodeID) > relayHeaderSize || len(payload) == 0 {
		return false
	}
	addr, tok, ep, maxInner, ok := m.selectUDPRelayTargetWithMTU(destNodeID)
	if !ok || addr == nil {
		return false
	}

	// Send single unfragmented SMUR DATA when within the endpoint's verified single-packet cap
	// (defaults to 1120B for strict 1280B tunnel safety; upgrades to 1200B once PMTU probe passes).
	if len(payload) <= maxInner {
		const hdrLen = 6 + relayHeaderSize + relayHeaderSize + udpRelayTokenSize
		var stackBuf [hdrLen + udpRelayMaxSinglePacketPayload]byte
		frame := stackBuf[:hdrLen+len(payload)]
		copy(frame[0:4], udpRelayMagic)
		frame[4] = udpRelayVersion
		frame[5] = udpRelayTypeData
		copy(frame[6:6+relayHeaderSize], selfID)
		copy(frame[6+relayHeaderSize:6+relayHeaderSize*2], destNodeID)
		copy(frame[6+relayHeaderSize*2:hdrLen], tok[:])
		copy(frame[hdrLen:], payload)
		_, err := m.writePrimaryUDP(frame, addr)
		if err == nil {
			return true
		}
		if len(payload) <= udpRelayMaxInnerPayload || !errors.Is(err, syscall.EMSGSIZE) {
			return false
		}
		// Local interface MTU rejected the unfragmented packet; immediately fall back to <=1120B frags.
		if ep != nil {
			atomic.StoreInt32(&ep.pmtuCap, udpRelayMaxInnerPayload)
		}
	}

	// Fragment into <= 1120B inner SMUR chunks so outer IPv4/IPv6 UDP stays <= 1274B (< 1280B MTU)
	// across PPPoE, cellular GTP, WireGuard, and IPsec tunnels without IP fragmentation blackholes.
	fragCnt := (len(payload) + udpRelayMaxInnerPayload - 1) / udpRelayMaxInnerPayload
	if fragCnt > udpRelayMaxFrags {
		return false
	}
	msgID := uint16(m.fragSeq.Add(1))
	chunkSize := (len(payload) + fragCnt - 1) / fragCnt
	const fragHdrLen = 6 + relayHeaderSize + relayHeaderSize + udpRelayTokenSize + 4
	offset := 0
	for idx := 0; idx < fragCnt; idx++ {
		end := offset + chunkSize
		if end > len(payload) || idx == fragCnt-1 {
			end = len(payload)
		}
		slice := payload[offset:end]
		var stackBuf [fragHdrLen + udpRelayMaxInnerPayload]byte
		frame := stackBuf[:fragHdrLen+len(slice)]
		copy(frame[0:4], udpRelayMagic)
		frame[4] = udpRelayVersion
		frame[5] = udpRelayTypeClientFrag
		copy(frame[6:6+relayHeaderSize], selfID)
		copy(frame[6+relayHeaderSize:6+relayHeaderSize*2], destNodeID)
		tokEnd := 6 + relayHeaderSize*2 + udpRelayTokenSize
		copy(frame[6+relayHeaderSize*2:tokEnd], tok[:])
		binary.BigEndian.PutUint16(frame[tokEnd:tokEnd+2], msgID)
		frame[tokEnd+2] = byte(idx)
		frame[tokEnd+3] = byte(fragCnt)
		copy(frame[fragHdrLen:], slice)
		if _, err := m.writePrimaryUDP(frame, addr); err != nil {
			return false
		}
		offset = end
	}
	return true
}

// ============================================================================
// Encrypted Zero-Knowledge WebSocket Relay (/relay)
// ============================================================================

func (m *MagicSock) updateRelayConfiguredLocked() {
	m.relayConfigured.Store(m.relayURL != "" && (m.relayToken != "" || m.relayAuthFn != nil))
}

func (m *MagicSock) enqueueRelayFrame(frame []byte) bool {
	if m.relayTxCh == nil {
		return false
	}
	select {
	case m.relayTxCh <- frame:
		return true
	default:
	}
	// Bounded queue saturated: evict oldest frame so interactive QUIC traffic stays fresh
	// and QUIC congestion control handles loss without stalling the transport send path.
	select {
	case <-m.relayTxCh:
		m.relayTxDrops.Add(1)
	default:
	}
	select {
	case m.relayTxCh <- frame:
		return true
	default:
		m.relayTxDrops.Add(1)
		return false
	}
}

func (m *MagicSock) drainRelayTxQueue() {
	if m.relayTxCh == nil {
		return
	}
	for {
		select {
		case <-m.relayTxCh:
		default:
			return
		}
	}
}

// SetLazyRelayDial enables on-demand WSS /relay dialing (used by pure-client mobile engines):
// /relay WSS is never dialed in the background and is opened strictly when SMUR UDP is unavailable
// and an outbound packet actually targets RelayAddr.
func (m *MagicSock) SetLazyRelayDial(lazy bool) {
	m.lazyRelayDial.Store(lazy)
	if lazy {
		m.closeIdleWSSRelayIfUDPActive(time.Now().UnixNano())
	} else {
		m.wakeRelayLoop()
	}
}

// IsWSSRelayConnected reports whether a fallback /relay WebSocket connection is currently open.
func (m *MagicSock) IsWSSRelayConnected() bool {
	return m.relayConnected.Load()
}

func (m *MagicSock) closeIdleWSSRelayIfUDPActive(nowNs int64) {
	if !m.relayConnected.Load() {
		return
	}
	lastRx := m.lastRelayRxNs.Load()
	if lastRx > 0 && time.Duration(nowNs-lastRx) < 15*time.Second {
		return
	}
	if !m.IsUDPRelayActive() {
		return
	}
	m.relayMu.Lock()
	sess := m.relaySession
	m.relaySession = nil
	m.relayConnected.Store(false)
	m.relayMu.Unlock()
	if sess != nil {
		sess.close()
	}
}

func toWebSocketURL(serverURL, pathPath string, query url.Values) (string, error) {
	u, err := url.Parse(strings.TrimSpace(serverURL))
	if err != nil {
		return "", err
	}
	switch strings.ToLower(u.Scheme) {
	case "http":
		u.Scheme = "ws"
	case "https":
		u.Scheme = "wss"
	case "ws", "wss":
	default:
		return "", fmt.Errorf("unsupported server URL scheme %q", u.Scheme)
	}
	u.Path = strings.TrimRight(u.Path, "/") + pathPath
	u.RawQuery = query.Encode()
	return u.String(), nil
}

func (m *MagicSock) wakeRelayLoop() {
	select {
	case m.relayWakeCh <- struct{}{}:
	default:
	}
}

func (m *MagicSock) ConfigureRelay(serverURL, accessToken, selfNodeID string) {
	m.SetSelfNodeID(selfNodeID)
	m.relayMu.Lock()
	urlChanged := m.relayURL != serverURL
	tokenChanged := m.relayToken != accessToken
	m.relayURL = serverURL
	m.relayToken = accessToken
	m.updateRelayConfiguredLocked()
	var old *wssRelaySession
	var cancelDial context.CancelFunc
	// Keep an already-open healthy /relay WebSocket intact when only the JWT token rotated!
	if urlChanged || serverURL == "" || accessToken == "" {
		m.relayGen++
		old = m.relaySession
		m.relaySession = nil
		m.relayConnected.Store(false)
		cancelDial = m.relayDialCancel
		m.relayDialCancel = nil
		m.relayDialCall = nil
	}
	if urlChanged || tokenChanged {
		m.relayNextDialAfter = time.Time{}
		m.relayDialBackoff = 0
	}
	needConnect := serverURL != "" && accessToken != "" && selfNodeID != "" && m.relaySession == nil &&
		!m.lazyRelayDial.Load() && !m.IsUDPRelayActive()
	m.relayMu.Unlock()

	if cancelDial != nil {
		cancelDial()
	}
	if old != nil {
		old.close()
	}
	if serverURL == "" || accessToken == "" {
		m.drainRelayTxQueue()
	}
	if needConnect {
		m.wakeRelayLoop()
	}
}

// WakeRelay immediately triggers a non-blocking single-flight /relay dial when SMUR UDP is unavailable (e.g. punch_start).
func (m *MagicSock) WakeRelay() {
	if !m.HasRelay() || m.lazyRelayDial.Load() || m.IsUDPRelayActive() {
		return
	}
	m.wakeRelayLoop()
	m.triggerAsyncRelayDial(true)
}

// ForceReconnectRelay drops a potentially stale /relay socket and establishes a fresh one immediately
// if SMUR UDP is not active.
func (m *MagicSock) ForceReconnectRelay() {
	if m.IsUDPRelayActive() {
		m.sendUDPRelayRegister()
		return
	}
	lastRx := m.lastRelayRxNs.Load()
	if lastRx > 0 && time.Since(time.Unix(0, lastRx)) < 10*time.Second {
		if m.relayConnected.Load() {
			return
		}
	}
	m.relayMu.Lock()
	m.relayGen++
	old := m.relaySession
	m.relaySession = nil
	m.relayConnected.Store(false)
	cancelDial := m.relayDialCancel
	m.relayDialCancel = nil
	m.relayDialCall = nil
	m.relayNextDialAfter = time.Time{}
	m.relayDialBackoff = 0
	m.relayMu.Unlock()
	if cancelDial != nil {
		cancelDial()
	}
	if old != nil {
		old.close()
	}
	if m.HasRelay() && !m.IsUDPRelayActive() {
		_, _ = m.ensureRelayConnected()
		if !m.lazyRelayDial.Load() {
			m.wakeRelayLoop()
		}
	}
}

func (m *MagicSock) DisconnectRelay() {
	m.clearUDPRelay()
	m.relayMu.Lock()
	m.relayGen++
	m.relayURL = ""
	m.relayToken = ""
	m.updateRelayConfiguredLocked()
	sess := m.relaySession
	m.relaySession = nil
	m.relayConnected.Store(false)
	cancelDial := m.relayDialCancel
	m.relayDialCancel = nil
	m.relayDialCall = nil
	m.relayNextDialAfter = time.Time{}
	m.relayDialBackoff = 0
	m.relayMu.Unlock()
	if cancelDial != nil {
		cancelDial()
	}
	if sess != nil {
		sess.close()
	}
	m.drainRelayTxQueue()
}

func (m *MagicSock) HasRelay() bool {
	if m.IsUDPRelayActive() {
		return true
	}
	return m.relayConfigured.Load()
}

func (m *MagicSock) shouldMaintainBackgroundWSSRelay() bool {
	if m.lazyRelayDial.Load() || m.IsUDPRelayActive() {
		return false
	}
	return m.relayConfigured.Load()
}

func (m *MagicSock) relayMaintainLoop() {
	backoff := 500 * time.Millisecond
	for {
		select {
		case <-m.closedCh:
			return
		default:
		}

		if m.shouldMaintainBackgroundWSSRelay() {
			if m.relayConnected.Load() {
				backoff = 500 * time.Millisecond
				select {
				case <-m.closedCh:
					return
				case <-m.relayWakeCh:
				}
				continue
			}

			if _, err := m.ensureRelayConnected(); err == nil {
				backoff = 500 * time.Millisecond
				continue
			}

			timer := time.NewTimer(backoff)
			select {
			case <-m.closedCh:
				timer.Stop()
				return
			case <-m.relayWakeCh:
				timer.Stop()
			case <-timer.C:
			}
			if backoff < 5*time.Second {
				backoff *= 2
			}
			continue
		}

		backoff = 500 * time.Millisecond
		select {
		case <-m.closedCh:
			return
		case <-m.relayWakeCh:
		}
	}
}

func (m *MagicSock) dialRelayWithAuth(ctx context.Context, serverURL, token, selfID string) (*websocket.Conn, *http.Response, error) {
	q := url.Values{}
	q.Set("nodeId", selfID)
	wsURL, err := toWebSocketURL(serverURL, "/relay", q)
	if err != nil {
		return nil, nil, err
	}
	hdr := http.Header{}
	hdr.Set("Authorization", "Bearer "+token)
	return m.relayDialer.DialContext(ctx, wsURL, hdr)
}

func (m *MagicSock) startRelayDialLocked(bypassCooldown bool) (*websocket.Conn, *relayDialCall, error) {
	select {
	case <-m.closedCh:
		return nil, nil, net.ErrClosed
	default:
	}
	if m.relaySession != nil {
		return m.relaySession.conn, nil, nil
	}
	if m.relayDialCall != nil {
		return nil, m.relayDialCall, nil
	}
	serverURL := m.relayURL
	token := m.relayToken
	authFn := m.relayAuthFn
	if serverURL == "" || (token == "" && authFn == nil) {
		return nil, nil, errors.New("relay is not configured")
	}
	if !bypassCooldown && !m.relayNextDialAfter.IsZero() && time.Now().Before(m.relayNextDialAfter) {
		return nil, nil, nil
	}
	call := &relayDialCall{done: make(chan struct{})}
	dialCtx, cancel := context.WithTimeout(context.Background(), relayDialTimeout)
	gen := m.relayGen
	m.relayDialCall = call
	m.relayDialCancel = cancel
	go m.runRelayDial(call, dialCtx, cancel, gen, serverURL, token, authFn)
	return nil, call, nil
}

// triggerAsyncRelayDial starts a deduplicated single-flight WSS dial without blocking the caller.
func (m *MagicSock) triggerAsyncRelayDial(bypassCooldown bool) {
	m.relayMu.Lock()
	_, _, _ = m.startRelayDialLocked(bypassCooldown)
	m.relayMu.Unlock()
}

func (m *MagicSock) ensureRelayConnected() (*websocket.Conn, error) {
	m.relayMu.Lock()
	conn, call, err := m.startRelayDialLocked(true)
	m.relayMu.Unlock()
	if err != nil || conn != nil {
		return conn, err
	}
	if call == nil {
		return nil, errors.New("relay dial unavailable")
	}
	select {
	case <-call.done:
		return call.conn, call.err
	case <-m.closedCh:
		return nil, net.ErrClosed
	}
}

func (m *MagicSock) finishRelayDialError(call *relayDialCall, gen uint64, err error) {
	var shouldDrain bool
	m.relayMu.Lock()
	if m.relayDialCall == call {
		m.relayDialCall = nil
		m.relayDialCancel = nil
	}
	if m.relayGen == gen {
		if m.relayDialBackoff < relayMinDialCooldown {
			m.relayDialBackoff = relayMinDialCooldown
		} else {
			m.relayDialBackoff *= 2
			if m.relayDialBackoff > relayMaxDialCooldown {
				m.relayDialBackoff = relayMaxDialCooldown
			}
		}
		m.relayNextDialAfter = time.Now().Add(m.relayDialBackoff)
		shouldDrain = m.relaySession == nil
	}
	m.relayMu.Unlock()
	if shouldDrain {
		m.drainRelayTxQueue()
	}
	call.err = err
	close(call.done)
}

func (m *MagicSock) runRelayDial(call *relayDialCall, dialCtx context.Context, cancel context.CancelFunc, gen uint64, serverURL, token string, authFn RelayAuthProvider) {
	defer cancel()

	selfID := m.getSelfNodeID()
	if authFn != nil {
		if freshURL, freshTok, freshID, aerr := authFn(dialCtx, false); aerr == nil && freshURL != "" && freshTok != "" {
			serverURL = freshURL
			token = freshTok
			if freshID != "" {
				selfID = freshID
				m.SetSelfNodeID(freshID)
			}
			m.relayMu.Lock()
			if m.relayGen == gen && m.relayURL != "" {
				m.relayURL = serverURL
				m.relayToken = token
				m.updateRelayConfiguredLocked()
			}
			m.relayMu.Unlock()
		}
	}

	if serverURL == "" || token == "" || selfID == "" {
		m.finishRelayDialError(call, gen, errors.New("relay is not configured"))
		return
	}

	conn, wsResp, err := m.dialRelayWithAuth(dialCtx, serverURL, token, selfID)
	if wsResp != nil && wsResp.Body != nil {
		_ = wsResp.Body.Close()
	}
	if err != nil && wsResp != nil && wsResp.StatusCode == http.StatusUnauthorized && authFn != nil {
		if freshURL, freshTok, freshID, rerr := authFn(dialCtx, true); rerr == nil && freshURL != "" && freshTok != "" {
			serverURL = freshURL
			token = freshTok
			if freshID != "" {
				selfID = freshID
				m.SetSelfNodeID(freshID)
			}
			m.relayMu.Lock()
			if m.relayGen == gen && m.relayURL != "" {
				m.relayURL = serverURL
				m.relayToken = token
				m.updateRelayConfiguredLocked()
			}
			m.relayMu.Unlock()
			var retryResp *http.Response
			conn, retryResp, err = m.dialRelayWithAuth(dialCtx, serverURL, token, selfID)
			if retryResp != nil && retryResp.Body != nil {
				_ = retryResp.Body.Close()
			}
		}
	}
	if err != nil {
		m.finishRelayDialError(call, gen, fmt.Errorf("dial relay %s: %w", serverURL, err))
		return
	}

	sess := newWSSRelaySession(conn)
	_ = conn.SetReadDeadline(time.Now().Add(relayReadTimeout))
	m.lastRelayRxNs.Store(time.Now().UnixNano())
	conn.SetPongHandler(func(string) error {
		m.lastRelayRxNs.Store(time.Now().UnixNano())
		_ = conn.SetReadDeadline(time.Now().Add(relayReadTimeout))
		return nil
	})
	conn.SetPingHandler(func(appData string) error {
		m.lastRelayRxNs.Store(time.Now().UnixNano())
		_ = conn.SetReadDeadline(time.Now().Add(relayReadTimeout))
		cp := append([]byte(nil), appData...)
		select {
		case sess.pongCh <- cp:
		default:
			select {
			case <-sess.pongCh:
			default:
			}
			select {
			case sess.pongCh <- cp:
			default:
			}
		}
		return nil
	})

	m.relayMu.Lock()
	if m.relayDialCall == call {
		m.relayDialCall = nil
		m.relayDialCancel = nil
	}
	closed := false
	select {
	case <-m.closedCh:
		closed = true
	default:
	}
	if closed || m.relayGen != gen || m.relayURL == "" {
		m.relayMu.Unlock()
		sess.close()
		call.err = errors.New("relay closed")
		close(call.done)
		return
	}
	if m.relaySession != nil {
		existing := m.relaySession.conn
		m.relayMu.Unlock()
		sess.close()
		call.conn = existing
		close(call.done)
		return
	}
	m.relaySession = sess
	m.relayConnected.Store(true)
	m.relayNextDialAfter = time.Time{}
	m.relayDialBackoff = 0
	m.relayMu.Unlock()

	go m.writeRelayLoop(sess)
	go m.readRelayLoop(sess)
	call.conn = conn
	close(call.done)
}

func (m *MagicSock) detachRelaySession(sess *wssRelaySession) {
	if sess == nil {
		return
	}
	stillConfigured := false
	m.relayMu.Lock()
	wasCurrent := m.relaySession == sess
	if wasCurrent {
		m.relaySession = nil
		m.relayConnected.Store(false)
		stillConfigured = m.relayURL != "" && (m.relayToken != "" || m.relayAuthFn != nil)
	}
	m.relayMu.Unlock()
	sess.close()
	if wasCurrent && stillConfigured {
		m.wakeRelayLoop()
	}
}

func (m *MagicSock) writeRelayLoop(sess *wssRelaySession) {
	ticker := time.NewTicker(relayPingPeriod)
	defer ticker.Stop()
	defer m.detachRelaySession(sess)

	for {
		// Always check stop/close before dequeueing a frame so a superseded session never steals queued packets.
		select {
		case <-m.closedCh:
			return
		case <-sess.stopCh:
			return
		default:
		}
		// Keep control pong replies orderly ahead of bulk data frames.
		select {
		case pongData := <-sess.pongCh:
			if err := sess.conn.WriteControl(websocket.PongMessage, pongData, time.Now().Add(relayWriteTimeout)); err != nil {
				return
			}
			continue
		default:
		}

		select {
		case <-m.closedCh:
			return
		case <-sess.stopCh:
			return
		case pongData := <-sess.pongCh:
			if err := sess.conn.WriteControl(websocket.PongMessage, pongData, time.Now().Add(relayWriteTimeout)); err != nil {
				return
			}
		case <-ticker.C:
			if err := sess.conn.WriteControl(websocket.PingMessage, nil, time.Now().Add(relayWriteTimeout)); err != nil {
				return
			}
		case frame := <-m.relayTxCh:
			select {
			case <-m.closedCh:
				return
			case <-sess.stopCh:
				if m.relayConfigured.Load() {
					m.enqueueRelayFrame(frame)
				}
				return
			default:
			}
			_ = sess.conn.SetWriteDeadline(time.Now().Add(relayWriteTimeout))
			if err := sess.conn.WriteMessage(websocket.BinaryMessage, frame); err != nil {
				return
			}
		}
	}
}

func (m *MagicSock) readRelayLoop(sess *wssRelaySession) {
	defer m.detachRelaySession(sess)

	for {
		msgType, data, err := sess.conn.ReadMessage()
		if err != nil {
			return
		}
		m.lastRelayRxNs.Store(time.Now().UnixNano())
		_ = sess.conn.SetReadDeadline(time.Now().Add(relayReadTimeout))
		if msgType != websocket.BinaryMessage || len(data) <= relayHeaderSize {
			continue
		}
		srcNodeID := strings.TrimRight(string(data[:relayHeaderSize]), "\x00 ")
		if srcNodeID == "" {
			continue
		}
		m.deliverIncomingRelayPayload(srcNodeID, data[relayHeaderSize:])
	}
}

func (m *MagicSock) writeRelayPacket(destNodeID string, payload []byte) error {
	if len(destNodeID) == 0 || len(destNodeID) > relayHeaderSize {
		return fmt.Errorf("invalid relay destination nodeId length %d", len(destNodeID))
	}
	select {
	case <-m.closedCh:
		return net.ErrClosed
	default:
	}
	// Fast path: stateless UDP relay (no outer TLS / no TCP-over-TCP HoL blocking!)
	if m.writeUDPRelayPacket(destNodeID, payload) {
		return nil
	}
	if !m.relayConfigured.Load() {
		return errors.New("relay is not configured")
	}

	frame := make([]byte, relayHeaderSize+len(payload))
	copy(frame[:relayHeaderSize], destNodeID)
	copy(frame[relayHeaderSize:], payload)
	m.enqueueRelayFrame(frame)
	if !m.relayConnected.Load() {
		m.triggerAsyncRelayDial(false)
	}
	return nil
}
