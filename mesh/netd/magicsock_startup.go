package netd

import (
	"crypto/ed25519"
	"fmt"
	"net"
	"net/netip"
	"time"

	"github.com/gorilla/websocket"

	"sshmon/mesh/conn/bypass"
	"sshmon/mesh/conn/sockopt"
)

func NewMagicSock(udpPort int, selfNodeID string, pub ed25519.PublicKey, priv ed25519.PrivateKey, lookup PeerKeyLookup, onDirect DirectReadyHook) (*MagicSock, error) {
	return newMagicSockWithPolicy(udpPort, selfNodeID, pub, priv, lookup, onDirect, nil, false, nil)
}

func newMagicSock(udpPort int, selfNodeID string, pub ed25519.PublicKey, priv ed25519.PrivateKey, lookup PeerKeyLookup, onDirect DirectReadyHook, statusChanged func(), relayOnly bool) (*MagicSock, error) {
	return newMagicSockWithPolicy(udpPort, selfNodeID, pub, priv, lookup, onDirect, statusChanged, relayOnly, nil)
}

func newMagicSockWithPolicy(udpPort int, selfNodeID string, pub ed25519.PublicKey, priv ed25519.PrivateKey, lookup PeerKeyLookup, onDirect DirectReadyHook, statusChanged func(), relayOnly bool, egressPolicy bypass.EgressPolicy) (*MagicSock, error) {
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
	sockopt.ApplyInteractiveUDP(udpConn)
	sockopt.ApplyInteractiveUDP(udp6Conn)
	_ = udpConn.SetReadBuffer(4 * 1024 * 1024)
	_ = udpConn.SetWriteBuffer(4 * 1024 * 1024)
	if udp6Conn != nil {
		_ = udp6Conn.SetReadBuffer(4 * 1024 * 1024)
		_ = udp6Conn.SetWriteBuffer(4 * 1024 * 1024)
	}

	m := &MagicSock{
		relayOnly:        relayOnly,
		udpConn:          udpConn,
		udp6Conn:         udp6Conn,
		udpConnDualStack: dualStackFallback,
		udpConnIPv4Only:  !dualStackFallback,
		selfID:           selfNodeID,
		pubKey:           pub,
		privKey:          priv,
		lookupKey:        lookup,
		onDirect:         onDirect,
		statusChanged:    statusChanged,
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
		homeRelayWake:    make(chan struct{}, 1),
	}
	m.boundIfIdx4.Store(-1)
	m.boundIfIdx6.Store(-1)
	m.udpEgressState.Store(defaultUDPEgressSnapshot(m.udpEgressGenSeq.Add(1)))
	if egressPolicy != nil {
		m.egressPolicy.Store(&egressPolicyHolder{policy: egressPolicy})
	}
	m.relayDialer = &websocket.Dialer{
		HandshakeTimeout: 8 * time.Second,
		ReadBufferSize:   32 * 1024,
		WriteBufferSize:  32 * 1024,
		NetDialContext:   m.dialRelayWSS,
	}
	// Apply initial egress policy BEFORE starting any background worker loops.
	m.RefreshBypassTUNBinding()

	if statusChanged != nil {
		m.relayStatusWake = make(chan struct{}, 1)
	}
	if !m.relayOnly {
		for i := 0; i < discoWorkerCount; i++ {
			go m.discoWorkerLoop()
		}
	}
	go m.readUDPLoop(udpConn, nil)
	if udp6Conn != nil {
		go m.readUDPLoop(udp6Conn, nil)
	}
	go m.keepaliveLoop()
	go m.relayMaintainLoop()
	go m.bypassRefreshLoop()
	go m.watchRelayStatus()
	return m, nil
}
