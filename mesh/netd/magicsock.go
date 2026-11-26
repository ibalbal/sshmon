package netd

import (
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"crypto/subtle"
	"encoding/binary"
	"errors"
	"fmt"
	"math/big"
	"net"
	"net/http"
	"net/netip"
	"net/url"
	"os"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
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

	relayHeaderSize         = 36
	defaultKeepalivePeriod  = 12 * time.Second
	directPathFreshDuration = 65 * time.Second
	birthdayAuxSocketCount  = 24
	relayPingPeriod         = 25 * time.Second
	relayReadTimeout        = 75 * time.Second
)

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
	data []byte
	addr net.Addr
}

type auxSocket struct {
	conn   *net.UDPConn
	closed chan struct{}
	once   sync.Once
}

func (a *auxSocket) Close() {
	a.once.Do(func() {
		close(a.closed)
		_ = a.conn.Close()
	})
}

type peerDirectState struct {
	bestAddr   *net.UDPAddr
	lastPong   time.Time
	rttNano    int64
	pinnedAux  *auxSocket
	waiters    []chan *net.UDPAddr
	sentNonces map[[12]byte]int64 // nonce -> sent unix nano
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

	stunMu      sync.Mutex
	pendingSTUN map[[12]byte]chan netip.AddrPort

	peerMu sync.Mutex
	peers  map[string]*peerDirectState

	relayMu       sync.Mutex
	relayWriteM   sync.Mutex
	relayURL      string
	relayToken    string
	relayConn     *websocket.Conn
	relayDialer   *websocket.Dialer
	relayAuthFn   RelayAuthProvider
	relayWakeCh   chan struct{}
	lastRelayRxNs atomic.Int64

	deadlineMu   sync.Mutex
	readDeadline time.Time
	deadlineWake chan struct{}
	readMu       sync.Mutex
	readTimer    *time.Timer

	keepalivePeriod time.Duration
	closedCh        chan struct{}
	closeOnce       sync.Once
}

func NewMagicSock(udpPort int, selfNodeID string, pub ed25519.PublicKey, priv ed25519.PrivateKey, lookup PeerKeyLookup, onDirect DirectReadyHook) (*MagicSock, error) {
	// Bind native AF_INET (udp4) first so IPv4 LAN/STUN packets never traverse IPv4-mapped AF_INET6 [::]
	// routes (which can fail with EHOSTUNREACH on macOS when FakeIP/TUN proxies manipulate IPv6 routing).
	var udpConn, udp6Conn *net.UDPConn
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
	}
	applyInteractiveUDPSocketOptions(udpConn)
	applyInteractiveUDPSocketOptions(udp6Conn)

	m := &MagicSock{
		udpConn:         udpConn,
		udp6Conn:        udp6Conn,
		selfID:          selfNodeID,
		pubKey:          pub,
		privKey:         priv,
		lookupKey:       lookup,
		onDirect:        onDirect,
		incomingCh:      make(chan rxPacket, 2048),
		pendingSTUN:     make(map[[12]byte]chan netip.AddrPort),
		peers:           make(map[string]*peerDirectState),
		relayDialer:     &websocket.Dialer{HandshakeTimeout: 8 * time.Second, ReadBufferSize: 32 * 1024, WriteBufferSize: 32 * 1024},
		relayWakeCh:     make(chan struct{}, 1),
		deadlineWake:    make(chan struct{}, 1),
		keepalivePeriod: defaultKeepalivePeriod,
		closedCh:        make(chan struct{}),
	}

	go m.readUDPLoop(udpConn, nil)
	if udp6Conn != nil {
		go m.readUDPLoop(udp6Conn, nil)
	}
	go m.keepaliveLoop()
	go m.relayMaintainLoop()
	return m, nil
}

func (m *MagicSock) SetRelayAuthProvider(fn RelayAuthProvider) {
	m.relayMu.Lock()
	m.relayAuthFn = fn
	m.relayMu.Unlock()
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
		m.peerMu.Lock()
		for _, ps := range m.peers {
			if ps.pinnedAux != nil {
				ps.pinnedAux.Close()
				ps.pinnedAux = nil
			}
			for _, w := range ps.waiters {
				close(w)
			}
			ps.waiters = nil
		}
		m.peerMu.Unlock()
		if m.udp6Conn != nil {
			_ = m.udp6Conn.Close()
		}
		err = m.udpConn.Close()
	})
	return err
}

func (m *MagicSock) ReadFrom(p []byte) (int, net.Addr, error) {
	m.readMu.Lock()
	defer m.readMu.Unlock()

	for {
		select {
		case <-m.closedCh:
			return 0, nil, net.ErrClosed
		default:
		}

		m.deadlineMu.Lock()
		dl := m.readDeadline
		m.deadlineMu.Unlock()

		var timeoutCh <-chan time.Time
		if !dl.IsZero() {
			wait := time.Until(dl)
			if wait <= 0 {
				return 0, nil, os.ErrDeadlineExceeded
			}
			// Fast non-blocking drain before arming/resetting the deadline timer.
			select {
			case <-m.closedCh:
				return 0, nil, net.ErrClosed
			case pkt := <-m.incomingCh:
				n := copy(p, pkt.data)
				return n, pkt.addr, nil
			default:
			}
			if m.readTimer == nil {
				m.readTimer = time.NewTimer(wait)
			} else {
				if !m.readTimer.Stop() {
					select {
					case <-m.readTimer.C:
					default:
					}
				}
				m.readTimer.Reset(wait)
			}
			timeoutCh = m.readTimer.C
		}

		stopActiveTimer := func() {
			if timeoutCh != nil && m.readTimer != nil {
				if !m.readTimer.Stop() {
					select {
					case <-m.readTimer.C:
					default:
					}
				}
			}
		}

		select {
		case <-m.closedCh:
			stopActiveTimer()
			return 0, nil, net.ErrClosed
		case pkt := <-m.incomingCh:
			stopActiveTimer()
			n := copy(p, pkt.data)
			return n, pkt.addr, nil
		case <-timeoutCh:
			return 0, nil, os.ErrDeadlineExceeded
		case <-m.deadlineWake:
			stopActiveTimer()
		}
	}
}

func (m *MagicSock) WriteTo(p []byte, addr net.Addr) (int, error) {
	select {
	case <-m.closedCh:
		return 0, net.ErrClosed
	default:
	}

	switch dst := addr.(type) {
	case RelayAddr:
		if err := m.writeRelayPacket(dst.NodeID, p); err != nil {
			return 0, err
		}
		return len(p), nil
	case *RelayAddr:
		if err := m.writeRelayPacket(dst.NodeID, p); err != nil {
			return 0, err
		}
		return len(p), nil
	case *net.UDPAddr:
		if aux := m.findPinnedAuxByAddr(dst); aux != nil {
			if n, err := aux.conn.WriteToUDP(p, normalizeUDPAddrForSocket(aux.conn, dst)); err == nil {
				return n, nil
			}
		}
		return m.writePrimaryUDP(p, dst)
	default:
		ua, err := net.ResolveUDPAddr("udp", addr.String())
		if err != nil {
			return 0, fmt.Errorf("unsupported packet addr %T (%s): %w", addr, addr.String(), err)
		}
		return m.writePrimaryUDP(p, ua)
	}
}

func (m *MagicSock) writePrimaryUDP(p []byte, dst *net.UDPAddr) (int, error) {
	if dst == nil {
		return 0, errors.New("nil udp destination")
	}
	if dst.IP.To4() == nil && m.udp6Conn != nil {
		return m.udp6Conn.WriteToUDP(p, dst)
	}
	return m.udpConn.WriteToUDP(p, normalizeUDPAddrForSocket(m.udpConn, dst))
}

func normalizeUDPAddrForSocket(sock *net.UDPConn, dst *net.UDPAddr) *net.UDPAddr {
	if dst == nil {
		return nil
	}
	if la, ok := sock.LocalAddr().(*net.UDPAddr); ok && la.IP.To4() != nil {
		if ip4 := dst.IP.To4(); ip4 != nil {
			return &net.UDPAddr{IP: ip4, Port: dst.Port, Zone: dst.Zone}
		}
	}
	return dst
}

func (m *MagicSock) findPinnedAuxByAddr(dst *net.UDPAddr) *auxSocket {
	if dst == nil {
		return nil
	}
	m.peerMu.Lock()
	defer m.peerMu.Unlock()
	for _, ps := range m.peers {
		if ps.pinnedAux != nil && ps.bestAddr != nil && udpAddrEqual(ps.bestAddr, dst) {
			return ps.pinnedAux
		}
	}
	return nil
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
	for {
		n, src, err := conn.ReadFromUDP(buf)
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
		// Copy slice before demuxing
		pkt := make([]byte, n)
		copy(pkt, buf[:n])

		// 1. RFC 5389 STUN packet: len >= 20, top 2 bits == 0, magic cookie at [4:8] == 0x2112A442
		if n >= 20 && (pkt[0]&0xC0) == 0x00 && binary.BigEndian.Uint32(pkt[4:8]) == stunMagicCookie {
			m.handleSTUNPacket(pkt)
			continue
		}

		// 2. Signed Disco Hole-Punching Frame: magic "SMDC"
		if n >= 4 && string(pkt[:4]) == discoMagic {
			m.handleDiscoPacket(conn, aux, src, pkt)
			continue
		}

		// 3. QUIC packet -> forward to incomingCh
		normSrc := canonicalizeUDPAddr(src)
		select {
		case m.incomingCh <- rxPacket{data: pkt, addr: normSrc}:
		case <-m.closedCh:
			return
		default:
			// Drop if incoming queue is completely saturated
		}
	}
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

func (m *MagicSock) querySTUNOnce(ctx context.Context, serverAddr string) (netip.AddrPort, error) {
	ua, err := net.ResolveUDPAddr("udp", serverAddr)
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
		if _, err := m.writePrimaryUDP(req, ua); err != nil {
			return netip.AddrPort{}, err
		}
		wait := 500 * time.Millisecond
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

// ClassifyDualSTUN classifies NAT behavior from dual-port STUN responses.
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
			if absDelta >= 1 && absDelta <= 8 {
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
	"lo", "utun", "tun", "tap", "awdl", "llw", "bridge", "docker", "veth", "br-", "virbr", "gif", "stf", "anpi", "wg", "tailscale",
	"vethernet", "vmnet", "vbox", "zerotier", "wintun", "wireguard", "isatap", "teredo",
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
	ifaces, err := net.Interfaces()
	if err != nil {
		return nil, nil, false
	}
	seenCandidate := make(map[string]bool)
	seenSubnet := make(map[string]bool)
	portStr := strconv.Itoa(udpPort)

	for _, iface := range ifaces {
		if iface.Flags&net.FlagUp == 0 || iface.Flags&net.FlagLoopback != 0 {
			continue
		}
		if isVirtualInterfaceName(iface.Name) {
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
				ep := net.JoinHostPort(addr.String(), portStr)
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
			} else if addr.Is6() && !addr.IsPrivate() {
				hasPublicIPv6 = true
				ep := net.JoinHostPort(addr.String(), portStr)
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

// ProbeNAT queries both STUN ports on the server and combines public STUN, IPv6, and physical LAN candidates.
func (m *MagicSock) ProbeNAT(ctx context.Context, stunAddr1, stunAddr2 string) (proto.NATType, []proto.CandidateEndpoint, []string) {
	candidates, lanSubnets, hasPublicIPv6 := DiscoverLocalInterfaces(m.UDPPort())

	var mapped1, mapped2 netip.AddrPort
	if stunAddr1 != "" {
		if ap, err := m.querySTUNOnce(ctx, stunAddr1); err == nil {
			mapped1 = ap
		}
	}
	if stunAddr2 != "" {
		if ap, err := m.querySTUNOnce(ctx, stunAddr2); err == nil {
			mapped2 = ap
		}
	}

	natType, stride := ClassifyDualSTUN(mapped1, mapped2, hasPublicIPv6)
	chosenMapped := mapped2
	if !chosenMapped.IsValid() {
		chosenMapped = mapped1
	}
	if chosenMapped.IsValid() {
		epStr := chosenMapped.String()
		already := false
		for _, c := range candidates {
			if c.Addr == epStr {
				already = true
				break
			}
		}
		if !already {
			candidates = append(candidates, proto.CandidateEndpoint{
				Addr:   epStr,
				Kind:   "stun4",
				Stride: stride,
			})
		}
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

func parseDiscoPacket(pkt []byte) (msgType byte, nonce [12]byte, tsNano int64, senderPub ed25519.PublicKey, senderID string, err error) {
	if len(pkt) < discoFixedPrefix+1+ed25519.SignatureSize || len(pkt) > 512 {
		return 0, nonce, 0, nil, "", errors.New("invalid disco packet size")
	}
	if string(pkt[0:4]) != discoMagic || pkt[4] != discoVersion {
		return 0, nonce, 0, nil, "", errors.New("invalid disco header")
	}
	msgType = pkt[5]
	if msgType != discoTypePing && msgType != discoTypePong {
		return 0, nonce, 0, nil, "", errors.New("unknown disco type")
	}
	bodyLen := len(pkt) - ed25519.SignatureSize
	pub := make([]byte, ed25519.PublicKeySize)
	copy(pub, pkt[26:58])
	sig := pkt[bodyLen:]
	if !ed25519.Verify(ed25519.PublicKey(pub), pkt[:bodyLen], sig) {
		return 0, nonce, 0, nil, "", errors.New("disco signature invalid")
	}
	copy(nonce[:], pkt[6:18])
	tsNano = int64(binary.BigEndian.Uint64(pkt[18:26]))
	senderID = string(pkt[58:bodyLen])
	return msgType, nonce, tsNano, ed25519.PublicKey(pub), senderID, nil
}

func (m *MagicSock) handleDiscoPacket(rxConn *net.UDPConn, aux *auxSocket, src *net.UDPAddr, pkt []byte) {
	msgType, nonce, tsNano, senderPub, senderID, err := parseDiscoPacket(pkt)
	if err != nil || senderID == "" || senderID == m.getSelfNodeID() {
		return
	}
	// Freshness window: reject replayed frames older than 5 minutes
	now := time.Now()
	skew := now.UnixNano() - tsNano
	if skew < 0 {
		skew = -skew
	}
	if skew > int64(5*time.Minute) {
		return
	}

	// Strictly verify senderID is an authorized peer in our directory and matches its registered Ed25519 public key!
	// Unknown, unapproved, or spoofed senders are silently dropped without leaking a signed PONG or allocating state.
	if m.lookupKey != nil {
		expectedPub, ok := m.lookupKey(senderID)
		if !ok || len(expectedPub) != ed25519.PublicKeySize || subtle.ConstantTimeCompare(senderPub, expectedPub) != 1 {
			return
		}
	}

	normSrc := canonicalizeUDPAddr(src)

	switch msgType {
	case discoTypePing:
		pong := m.buildDiscoPacket(discoTypePong, nonce, now.UnixNano())
		_, _ = rxConn.WriteToUDP(pong, normalizeUDPAddrForSocket(rxConn, normSrc))
		// Learn peer's live NAT-translated UDP source and, if we do not yet have a fresh
		// verified PONG on our side, immediately fire a reverse PING back to normSrc so
		// our own WaitDirectAddr resolves in 1x peer RTT even when peer's NAT translated its port!
		needReversePing := m.recordLearnedAddr(senderID, normSrc, aux, false, nonce, now)
		if needReversePing {
			revNonce := m.registerSentNonce(senderID)
			revPing := m.buildDiscoPacket(discoTypePing, revNonce, now.UnixNano())
			_, _ = rxConn.WriteToUDP(revPing, normalizeUDPAddrForSocket(rxConn, normSrc))
		}
	case discoTypePong:
		_ = m.recordLearnedAddr(senderID, normSrc, aux, true, nonce, now)
	}
}

func (m *MagicSock) recordLearnedAddr(peerID string, addr *net.UDPAddr, aux *auxSocket, isPong bool, nonce [12]byte, now time.Time) (needReversePing bool) {
	var notifyWaiters []chan *net.UDPAddr
	var rtt time.Duration

	m.peerMu.Lock()
	ps := m.ensurePeerStateLocked(peerID)
	if isPong {
		if sentAt, ok := ps.sentNonces[nonce]; ok {
			rtt = time.Duration(now.UnixNano() - sentAt)
			if rtt < 0 {
				rtt = 0
			}
			ps.rttNano = int64(rtt)
			delete(ps.sentNonces, nonce)
		}
		// Prefer primary socket over auxiliary socket when primary succeeds
		if aux == nil || ps.pinnedAux == nil || ps.bestAddr == nil || time.Since(ps.lastPong) > 10*time.Second {
			if ps.pinnedAux != nil && ps.pinnedAux != aux {
				ps.pinnedAux.Close()
			}
			ps.pinnedAux = aux
			ps.bestAddr = addr
		}
		ps.lastPong = now
		notifyWaiters = ps.waiters
		ps.waiters = nil
	} else {
		if ps.bestAddr == nil || ps.lastPong.IsZero() || time.Since(ps.lastPong) > 10*time.Second {
			if aux == nil || ps.pinnedAux == nil {
				ps.bestAddr = addr
			}
		}
		if ps.lastPong.IsZero() || time.Since(ps.lastPong) > 3*time.Second || len(ps.waiters) > 0 {
			needReversePing = true
		}
	}
	m.peerMu.Unlock()

	if isPong {
		for _, w := range notifyWaiters {
			select {
			case w <- addr:
			default:
			}
			close(w)
		}
		if m.onDirect != nil {
			go m.onDirect(peerID, addr, rtt)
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
	if len(ps.sentNonces) > 128 {
		ps.sentNonces = make(map[[12]byte]int64)
	}
	ps.sentNonces[nonce] = now
	m.peerMu.Unlock()
	return nonce
}

// VerifiedUDPAddr returns a peer's direct UDP address if a verified SMDC PONG was received within maxAge.
func (m *MagicSock) VerifiedUDPAddr(peerID string, maxAge time.Duration) (*net.UDPAddr, time.Duration, bool) {
	if maxAge <= 0 {
		maxAge = directPathFreshDuration
	}
	m.peerMu.Lock()
	defer m.peerMu.Unlock()
	ps, ok := m.peers[peerID]
	if !ok || ps.bestAddr == nil || ps.lastPong.IsZero() {
		return nil, 0, false
	}
	if time.Since(ps.lastPong) > maxAge {
		return nil, 0, false
	}
	return ps.bestAddr, time.Duration(ps.rttNano), true
}

// InvalidatePeerDirect clears a peer's cached direct UDP address when a direct QUIC dial fails.
func (m *MagicSock) InvalidatePeerDirect(peerID string) {
	m.peerMu.Lock()
	if ps, ok := m.peers[peerID]; ok {
		if ps.pinnedAux != nil {
			ps.pinnedAux.Close()
			ps.pinnedAux = nil
		}
		ps.bestAddr = nil
		ps.lastPong = time.Time{}
	}
	m.peerMu.Unlock()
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

// StartPunch sends signed SMDC PING bursts to peer's LAN, IPv6, and STUN endpoints (including Stride predictions),
// and launches bounded Birthday-Paradox auxiliary UDP probes when hard_symmetric <-> easy_cone is detected.
func (m *MagicSock) StartPunch(ctx context.Context, selfNAT proto.NATType, peer proto.NodeInfo) {
	if peer.ID == "" || peer.ID == m.getSelfNodeID() {
		return
	}
	targets, stunTargets := expandPunchTargets(peer.Endpoints, peer.NATType)
	if learned := m.learnedCandidateAddr(peer.ID); learned != nil {
		already := false
		for _, t := range targets {
			if udpAddrEqual(t, learned) {
				already = true
				break
			}
		}
		if !already {
			targets = append([]*net.UDPAddr{learned}, targets...)
		}
	}
	if len(targets) == 0 {
		return
	}

	// If one side is hard_symmetric and the other is easy_cone, run bounded Birthday-Paradox probe
	if len(stunTargets) > 0 {
		if selfNAT == proto.NATHardSymmetric && peer.NATType == proto.NATEasyCone {
			go m.runBirthdayAuxProbes(ctx, peer.ID, stunTargets[0])
		} else if selfNAT == proto.NATEasyCone && peer.NATType == proto.NATHardSymmetric {
			// Easy-cone side sends spread probes toward peer's public IP across random ports to open cone filter
			spread := generateRandomPortSpread(stunTargets[0], birthdayAuxSocketCount)
			targets = append(targets, spread...)
		}
	}

	go func() {
		for round := 0; round < 5; round++ {
			if _, _, ok := m.VerifiedUDPAddr(peer.ID, 5*time.Second); ok && round > 0 {
				return
			}
			for _, dst := range targets {
				select {
				case <-ctx.Done():
					return
				case <-m.closedCh:
					return
				default:
				}
				nonce := m.registerSentNonce(peer.ID)
				ping := m.buildDiscoPacket(discoTypePing, nonce, time.Now().UnixNano())
				_, _ = m.writePrimaryUDP(ping, dst)
			}
			if learned := m.learnedCandidateAddr(peer.ID); learned != nil {
				inStatic := false
				for _, dst := range targets {
					if udpAddrEqual(dst, learned) {
						inStatic = true
						break
					}
				}
				if !inStatic {
					nonce := m.registerSentNonce(peer.ID)
					ping := m.buildDiscoPacket(discoTypePing, nonce, time.Now().UnixNano())
					_, _ = m.writePrimaryUDP(ping, learned)
				}
			}
			timer := time.NewTimer(90 * time.Millisecond)
			select {
			case <-ctx.Done():
				timer.Stop()
				return
			case <-m.closedCh:
				timer.Stop()
				return
			case <-timer.C:
			}
		}
	}()
}

func expandPunchTargets(endpoints []proto.CandidateEndpoint, peerNAT proto.NATType) (all []*net.UDPAddr, stunBase []*net.UDPAddr) {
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

	for _, ep := range endpoints {
		ua, err := net.ResolveUDPAddr("udp", ep.Addr)
		if err != nil || ua == nil {
			continue
		}
		addAddr(ua)
		if ep.Kind == "stun4" {
			stunBase = append(stunBase, canonicalizeUDPAddr(ua))
			stride := ep.Stride
			if stride == 0 && peerNAT == proto.NATSequentialSymmetric {
				stride = 1
			}
			if stride != 0 {
				for k := 1; k <= 8; k++ {
					nextPort := ua.Port + k*stride
					if nextPort > 1024 && nextPort <= 65535 {
						addAddr(&net.UDPAddr{IP: ua.IP, Port: nextPort, Zone: ua.Zone})
					}
				}
			}
		}
	}
	return all, stunBase
}

func generateRandomPortSpread(base *net.UDPAddr, count int) []*net.UDPAddr {
	if base == nil || count <= 0 {
		return nil
	}
	out := make([]*net.UDPAddr, 0, count)
	for i := 0; i < count; i++ {
		n, err := rand.Int(rand.Reader, big.NewInt(64511))
		if err != nil {
			continue
		}
		port := 1024 + int(n.Int64())
		out = append(out, &net.UDPAddr{IP: base.IP, Port: port, Zone: base.Zone})
	}
	return out
}

func (m *MagicSock) runBirthdayAuxProbes(ctx context.Context, peerID string, target *net.UDPAddr) {
	if target == nil {
		return
	}
	auxList := make([]*auxSocket, 0, birthdayAuxSocketCount)
	defer func() {
		// Close all auxiliary sockets except any one that got promoted to pinnedAux!
		m.peerMu.Lock()
		var pinned *auxSocket
		if ps, ok := m.peers[peerID]; ok {
			pinned = ps.pinnedAux
		}
		m.peerMu.Unlock()
		for _, a := range auxList {
			if a != pinned {
				a.Close()
			}
		}
	}()

	for i := 0; i < birthdayAuxSocketCount; i++ {
		select {
		case <-ctx.Done():
			return
		case <-m.closedCh:
			return
		default:
		}
		c, err := net.ListenUDP("udp", &net.UDPAddr{Port: 0})
		if err != nil {
			continue
		}
		applyInteractiveUDPSocketOptions(c)
		aux := &auxSocket{conn: c, closed: make(chan struct{})}
		auxList = append(auxList, aux)
		go m.readUDPLoop(c, aux)

		nonce := m.registerSentNonce(peerID)
		ping := m.buildDiscoPacket(discoTypePing, nonce, time.Now().UnixNano())
		_, _ = c.WriteToUDP(ping, normalizeUDPAddrForSocket(c, target))
	}

	// Wait up to 4 seconds or until a direct path is verified
	deadline := time.NewTimer(4 * time.Second)
	defer deadline.Stop()
	ticker := time.NewTicker(100 * time.Millisecond)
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
			list = append(list, target{peerID: pid, addr: ps.bestAddr, aux: ps.pinnedAux})
		}
	}
	m.peerMu.Unlock()

	for _, t := range list {
		nonce := m.registerSentNonce(t.peerID)
		ping := m.buildDiscoPacket(discoTypePing, nonce, time.Now().UnixNano())
		if t.aux != nil {
			_, _ = t.aux.conn.WriteToUDP(ping, normalizeUDPAddrForSocket(t.aux.conn, t.addr))
		} else {
			_, _ = m.writePrimaryUDP(ping, t.addr)
		}
	}
}

// ============================================================================
// Encrypted Zero-Knowledge WebSocket Relay (/relay)
// ============================================================================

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
	m.relayURL = serverURL
	m.relayToken = accessToken
	var old *websocket.Conn
	// Keep an already-open healthy /relay WebSocket intact when only the JWT token rotated!
	if urlChanged || serverURL == "" || accessToken == "" {
		old = m.relayConn
		m.relayConn = nil
	}
	needConnect := serverURL != "" && accessToken != "" && selfNodeID != "" && m.relayConn == nil
	m.relayMu.Unlock()

	if old != nil {
		_ = old.Close()
	}
	if needConnect {
		m.wakeRelayLoop()
	}
}

// WakeRelay immediately triggers a /relay check or reconnect (e.g. when a peer sends punch_start).
func (m *MagicSock) WakeRelay() {
	if !m.HasRelay() {
		return
	}
	m.wakeRelayLoop()
	go func() {
		_, _ = m.ensureRelayConnected()
	}()
}

// ForceReconnectRelay drops a potentially stale /relay socket and establishes a fresh one immediately.
// If the shared /relay WebSocket had healthy inbound traffic within the last 10s, keep it intact so
// one peer's transient dial error never kicks another peer's active relay session.
func (m *MagicSock) ForceReconnectRelay() {
	lastRx := m.lastRelayRxNs.Load()
	if lastRx > 0 && time.Since(time.Unix(0, lastRx)) < 10*time.Second {
		m.relayMu.Lock()
		hasConn := m.relayConn != nil
		m.relayMu.Unlock()
		if hasConn {
			return
		}
	}
	m.relayMu.Lock()
	old := m.relayConn
	m.relayConn = nil
	m.relayMu.Unlock()
	if old != nil {
		_ = old.Close()
	}
	if m.HasRelay() {
		_, _ = m.ensureRelayConnected()
		m.wakeRelayLoop()
	}
}

func (m *MagicSock) DisconnectRelay() {
	m.relayMu.Lock()
	m.relayURL = ""
	m.relayToken = ""
	conn := m.relayConn
	m.relayConn = nil
	m.relayMu.Unlock()
	if conn != nil {
		_ = conn.Close()
	}
}

func (m *MagicSock) HasRelay() bool {
	m.relayMu.Lock()
	defer m.relayMu.Unlock()
	return m.relayURL != "" && (m.relayToken != "" || m.relayAuthFn != nil)
}

func (m *MagicSock) relayMaintainLoop() {
	backoff := 500 * time.Millisecond
	for {
		select {
		case <-m.closedCh:
			return
		default:
		}

		if m.HasRelay() {
			m.relayMu.Lock()
			alreadyConnected := m.relayConn != nil
			m.relayMu.Unlock()
			if alreadyConnected {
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

func (m *MagicSock) ensureRelayConnected() (*websocket.Conn, error) {
	m.relayMu.Lock()
	if m.relayConn != nil {
		c := m.relayConn
		m.relayMu.Unlock()
		return c, nil
	}
	serverURL := m.relayURL
	token := m.relayToken
	authFn := m.relayAuthFn
	m.relayMu.Unlock()

	dialCtx, cancel := context.WithTimeout(context.Background(), 8*time.Second)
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
			if m.relayURL != "" {
				m.relayURL = serverURL
				m.relayToken = token
			}
			m.relayMu.Unlock()
		}
	}

	if serverURL == "" || token == "" || selfID == "" {
		return nil, errors.New("relay is not configured")
	}

	conn, wsResp, err := m.dialRelayWithAuth(dialCtx, serverURL, token, selfID)
	if err != nil && wsResp != nil && wsResp.StatusCode == http.StatusUnauthorized && authFn != nil {
		if freshURL, freshTok, freshID, rerr := authFn(dialCtx, true); rerr == nil && freshURL != "" && freshTok != "" {
			serverURL = freshURL
			token = freshTok
			if freshID != "" {
				selfID = freshID
				m.SetSelfNodeID(freshID)
			}
			m.relayMu.Lock()
			if m.relayURL != "" {
				m.relayURL = serverURL
				m.relayToken = token
			}
			m.relayMu.Unlock()
			conn, _, err = m.dialRelayWithAuth(dialCtx, serverURL, token, selfID)
		}
	}
	if err != nil {
		return nil, fmt.Errorf("dial relay %s: %w", serverURL, err)
	}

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
		m.relayWriteM.Lock()
		defer m.relayWriteM.Unlock()
		return conn.WriteControl(websocket.PongMessage, []byte(appData), time.Now().Add(5*time.Second))
	})

	m.relayMu.Lock()
	if m.relayConn != nil {
		existing := m.relayConn
		m.relayMu.Unlock()
		_ = conn.Close()
		return existing, nil
	}
	// Verify relay wasn't cleared concurrently
	if m.relayURL == "" {
		m.relayMu.Unlock()
		_ = conn.Close()
		return nil, errors.New("relay closed")
	}
	m.relayConn = conn
	m.relayMu.Unlock()

	done := make(chan struct{})
	go m.pingRelayLoop(conn, done)
	go m.readRelayLoop(conn, done)
	return conn, nil
}

func (m *MagicSock) pingRelayLoop(conn *websocket.Conn, done <-chan struct{}) {
	ticker := time.NewTicker(relayPingPeriod)
	defer ticker.Stop()
	for {
		select {
		case <-m.closedCh:
			return
		case <-done:
			return
		case <-ticker.C:
			m.relayWriteM.Lock()
			err := conn.WriteControl(websocket.PingMessage, nil, time.Now().Add(5*time.Second))
			m.relayWriteM.Unlock()
			if err != nil {
				_ = conn.Close()
				return
			}
		}
	}
}

func (m *MagicSock) readRelayLoop(conn *websocket.Conn, done chan struct{}) {
	defer func() {
		close(done)
		stillConfigured := false
		m.relayMu.Lock()
		if m.relayConn == conn {
			m.relayConn = nil
		}
		stillConfigured = m.relayURL != "" && (m.relayToken != "" || m.relayAuthFn != nil)
		m.relayMu.Unlock()
		_ = conn.Close()
		if stillConfigured {
			m.wakeRelayLoop()
		}
	}()

	for {
		msgType, data, err := conn.ReadMessage()
		if err != nil {
			return
		}
		m.lastRelayRxNs.Store(time.Now().UnixNano())
		_ = conn.SetReadDeadline(time.Now().Add(relayReadTimeout))
		if msgType != websocket.BinaryMessage || len(data) <= relayHeaderSize {
			continue
		}
		srcNodeID := strings.TrimRight(string(data[:relayHeaderSize]), "\x00 ")
		if srcNodeID == "" {
			continue
		}
		payload := make([]byte, len(data)-relayHeaderSize)
		copy(payload, data[relayHeaderSize:])

		select {
		case m.incomingCh <- rxPacket{data: payload, addr: RelayAddr{NodeID: srcNodeID}}:
		case <-m.closedCh:
			return
		default:
		}
	}
}

func (m *MagicSock) writeRelayPacket(destNodeID string, payload []byte) error {
	if len(destNodeID) == 0 || len(destNodeID) > relayHeaderSize {
		return fmt.Errorf("invalid relay destination nodeId length %d", len(destNodeID))
	}
	conn, err := m.ensureRelayConnected()
	if err != nil {
		return err
	}

	frame := make([]byte, relayHeaderSize+len(payload))
	copy(frame[:relayHeaderSize], destNodeID)
	copy(frame[relayHeaderSize:], payload)

	m.relayWriteM.Lock()
	_ = conn.SetWriteDeadline(time.Now().Add(5 * time.Second))
	err = conn.WriteMessage(websocket.BinaryMessage, frame)
	m.relayWriteM.Unlock()
	if err != nil {
		m.relayMu.Lock()
		if m.relayConn == conn {
			m.relayConn = nil
		}
		m.relayMu.Unlock()
		_ = conn.Close()
		return err
	}
	return nil
}
