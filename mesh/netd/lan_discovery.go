package netd

import (
	"crypto/ed25519"
	"crypto/subtle"
	"encoding/binary"
	"errors"
	"net"
	"net/netip"
	"strconv"
	"sync"
	"sync/atomic"
	"time"

	"sshmon/mesh/conn/bypass"

	"golang.org/x/net/ipv4"
	"golang.org/x/net/ipv6"

	"sshmon/mesh/proto"
)

// Zero-Server LAN mDNS/Multicast Discovery (proto.BonjourServiceType = "_airtty-mesh._udp" / SMLD v1):
// Peers on the same L2/Wi-Fi segment exchange Ed25519-signed beacons over administratively
// scoped IPv4 multicast (239.255.77.83:41829) and IPv6 link-local multicast ([ff02::7373:686d]:41829),
// verifying TOFU-pinned Ed25519 identities before triggering immediate <50ms Direct mTLS QUIC.
const (
	lanBonjourServiceType = proto.BonjourServiceType
	lanBeaconMagic        = "SMLD"
	lanBeaconVersion      = byte(1)
	lanBeaconTypeAnnounce = byte(1)
	lanBeaconTypeQuery    = byte(2)
	lanBeaconFixedPrefix  = 4 + 1 + 1 + 8 + 2 + 2 + ed25519.PublicKeySize + 1 // 51 bytes

	defaultLANMulticastPort = 41829
	lanBeaconMaxSkew        = 2 * time.Minute
	lanAnnounceInterval     = 20 * time.Second
)

var (
	lanMulticastIPv4 = net.IPv4(239, 255, 77, 83)
	lanMulticastIPv6 = net.ParseIP("ff02::7373:686d")
)

type lanDiscoverer struct {
	daemon *Daemon
	port   int

	conn4 net.PacketConn
	p4    *ipv4.PacketConn
	conn6 net.PacketConn
	p6    *ipv6.PacketConn

	replyAtNs atomic.Int64
	paused    atomic.Bool
	closedCh  chan struct{}
	closeOnce sync.Once
	wg        sync.WaitGroup
	ifMu      sync.Mutex
	txMu      sync.Mutex
}

func startLANDiscoverer(d *Daemon, portOverride int) *lanDiscoverer {
	if d == nil || portOverride < 0 {
		return nil
	}
	port := defaultLANMulticastPort
	if portOverride > 0 {
		port = portOverride
	}

	ld := &lanDiscoverer{
		daemon:   d,
		port:     port,
		closedCh: make(chan struct{}),
	}

	addr4 := net.JoinHostPort("0.0.0.0", strconv.Itoa(port))
	if c4, err := listenMulticastSharedUDP("udp4", addr4); err == nil {
		ld.conn4 = c4
		ld.p4 = ipv4.NewPacketConn(c4)
		_ = ld.p4.SetMulticastTTL(2)
		_ = ld.p4.SetMulticastLoopback(true)
	}

	addr6 := net.JoinHostPort("::", strconv.Itoa(port))
	if c6, err := listenMulticastSharedUDP("udp6", addr6); err == nil {
		ld.conn6 = c6
		ld.p6 = ipv6.NewPacketConn(c6)
		_ = ld.p6.SetMulticastHopLimit(2)
		_ = ld.p6.SetMulticastLoopback(true)
	}

	if ld.conn4 == nil && ld.conn6 == nil {
		return nil
	}

	ld.RefreshInterfaces()
	if ld.conn4 != nil {
		ld.wg.Add(1)
		go ld.readLoop(ld.conn4)
	}
	if ld.conn6 != nil {
		ld.wg.Add(1)
		go ld.readLoop(ld.conn6)
	}
	ld.wg.Add(1)
	go ld.announceLoop()

	// Fire an immediate Query + Announce burst so warm peers reply in <10ms on startup.
	go ld.TriggerProbe()
	return ld
}

func (l *lanDiscoverer) Close() {
	if l == nil {
		return
	}
	l.closeOnce.Do(func() {
		close(l.closedCh)
		if l.conn4 != nil {
			_ = l.conn4.Close()
		}
		if l.conn6 != nil {
			_ = l.conn6.Close()
		}
		l.wg.Wait()
	})
}

func (l *lanDiscoverer) SetPaused(paused bool) {
	if l == nil {
		return
	}
	wasPaused := l.paused.Swap(paused)
	if wasPaused && !paused {
		l.RefreshInterfaces()
		go l.TriggerProbe()
	}
}

func (l *lanDiscoverer) RefreshInterfaces() {
	if l == nil {
		return
	}
	l.ifMu.Lock()
	defer l.ifMu.Unlock()

	ifaces, err := net.Interfaces()
	if err != nil {
		return
	}
	group4 := &net.UDPAddr{IP: lanMulticastIPv4}
	group6 := &net.UDPAddr{IP: lanMulticastIPv6}
	for i := range ifaces {
		iface := ifaces[i]
		if iface.Flags&net.FlagUp == 0 {
			continue
		}
		if iface.Flags&net.FlagLoopback == 0 && (iface.Flags&net.FlagMulticast == 0 || bypass.IsPlatformVirtualInterface(iface)) {
			continue
		}
		if l.p4 != nil {
			_ = l.p4.JoinGroup(&iface, group4)
		}
		if l.p6 != nil {
			_ = l.p6.JoinGroup(&iface, group6)
		}
	}
}

func (l *lanDiscoverer) TriggerProbe() {
	if l == nil || l.paused.Load() {
		return
	}
	select {
	case <-l.closedCh:
		return
	default:
	}
	l.broadcastPacket(lanBeaconTypeQuery)
	l.broadcastPacket(lanBeaconTypeAnnounce)
}

func (l *lanDiscoverer) announceLoop() {
	defer l.wg.Done()
	ticker := time.NewTicker(lanAnnounceInterval)
	defer ticker.Stop()
	for {
		select {
		case <-l.closedCh:
			return
		case <-ticker.C:
			if !l.paused.Load() {
				l.broadcastPacket(lanBeaconTypeAnnounce)
			}
		}
	}
}

func buildLANBeaconPacket(
	msgType byte,
	nodeID string,
	udp4Port, udp6Port int,
	pub ed25519.PublicKey,
	priv ed25519.PrivateKey,
	now time.Time,
) ([]byte, error) {
	if len(nodeID) == 0 || len(nodeID) > 64 || len(pub) != ed25519.PublicKeySize || len(priv) != ed25519.PrivateKeySize {
		return nil, errors.New("invalid lan beacon identity")
	}
	if udp4Port < 0 || udp4Port > 65535 {
		udp4Port = 0
	}
	if udp6Port < 0 || udp6Port > 65535 {
		udp6Port = 0
	}
	bodyLen := lanBeaconFixedPrefix + len(nodeID)
	pkt := make([]byte, bodyLen+ed25519.SignatureSize)
	copy(pkt[0:4], lanBeaconMagic)
	pkt[4] = lanBeaconVersion
	pkt[5] = msgType
	binary.BigEndian.PutUint64(pkt[6:14], uint64(now.UnixNano()))
	binary.BigEndian.PutUint16(pkt[14:16], uint16(udp4Port))
	binary.BigEndian.PutUint16(pkt[16:18], uint16(udp6Port))
	copy(pkt[18:50], pub)
	pkt[50] = byte(len(nodeID))
	copy(pkt[51:bodyLen], nodeID)
	sig := ed25519.Sign(priv, pkt[:bodyLen])
	copy(pkt[bodyLen:], sig)
	return pkt, nil
}

func parseLANBeaconHeader(pkt []byte) (
	msgType byte,
	tsNano int64,
	udp4Port int,
	udp6Port int,
	senderPub ed25519.PublicKey,
	nodeID string,
	bodyLen int,
	err error,
) {
	if len(pkt) < lanBeaconFixedPrefix+1+ed25519.SignatureSize || len(pkt) > 256 {
		return 0, 0, 0, 0, nil, "", 0, errors.New("invalid lan beacon size")
	}
	if pkt[0] != 'S' || pkt[1] != 'M' || pkt[2] != 'L' || pkt[3] != 'D' || pkt[4] != lanBeaconVersion {
		return 0, 0, 0, 0, nil, "", 0, errors.New("invalid lan beacon magic")
	}
	msgType = pkt[5]
	if msgType != lanBeaconTypeAnnounce && msgType != lanBeaconTypeQuery {
		return 0, 0, 0, 0, nil, "", 0, errors.New("unknown lan beacon type")
	}
	idLen := int(pkt[50])
	bodyLen = lanBeaconFixedPrefix + idLen
	if idLen == 0 || idLen > 64 || bodyLen+ed25519.SignatureSize != len(pkt) {
		return 0, 0, 0, 0, nil, "", 0, errors.New("invalid lan beacon id length")
	}
	tsNano = int64(binary.BigEndian.Uint64(pkt[6:14]))
	udp4Port = int(binary.BigEndian.Uint16(pkt[14:16]))
	udp6Port = int(binary.BigEndian.Uint16(pkt[16:18]))
	senderPub = ed25519.PublicKey(pkt[18:50])
	nodeID = string(pkt[51:bodyLen])
	return msgType, tsNano, udp4Port, udp6Port, senderPub, nodeID, bodyLen, nil
}

func (l *lanDiscoverer) makeSelfBeacon(msgType byte) []byte {
	ms := l.daemon.MagicSock()
	if ms == nil {
		return nil
	}
	selfID := l.daemon.SelfNodeID()
	if selfID == "" {
		return nil
	}
	pkt, err := buildLANBeaconPacket(
		msgType,
		selfID,
		ms.UDPPort(),
		ms.UDP6Port(),
		l.daemon.pubKey,
		l.daemon.privKey,
		time.Now(),
	)
	if err != nil {
		return nil
	}
	return pkt
}

func (l *lanDiscoverer) broadcastPacket(msgType byte) {
	pkt := l.makeSelfBeacon(msgType)
	if len(pkt) == 0 {
		return
	}
	ifaces, _ := net.Interfaces()
	l.txMu.Lock()
	defer l.txMu.Unlock()
	select {
	case <-l.closedCh:
		return
	default:
	}
	if l.conn4 != nil && l.p4 != nil {
		dst4 := &net.UDPAddr{IP: lanMulticastIPv4, Port: l.port}
		_, _ = l.conn4.WriteTo(pkt, dst4)
		for i := range ifaces {
			iface := ifaces[i]
			if iface.Flags&net.FlagUp == 0 {
				continue
			}
			if iface.Flags&net.FlagLoopback == 0 && (iface.Flags&net.FlagMulticast == 0 || bypass.IsPlatformVirtualInterface(iface)) {
				continue
			}
			_ = l.p4.SetMulticastInterface(&iface)
			_, _ = l.p4.WriteTo(pkt, nil, dst4)
		}
	}
	if l.conn6 != nil && l.p6 != nil {
		for i := range ifaces {
			iface := ifaces[i]
			if iface.Flags&net.FlagUp == 0 {
				continue
			}
			if iface.Flags&net.FlagLoopback == 0 && (iface.Flags&net.FlagMulticast == 0 || bypass.IsPlatformVirtualInterface(iface)) {
				continue
			}
			_ = l.p6.SetMulticastInterface(&iface)
			dst6 := &net.UDPAddr{IP: lanMulticastIPv6, Port: l.port, Zone: iface.Name}
			_, _ = l.p6.WriteTo(pkt, nil, dst6)
		}
	}
}

func (l *lanDiscoverer) readLoop(conn net.PacketConn) {
	defer l.wg.Done()
	buf := make([]byte, 512)
	for {
		n, src, err := conn.ReadFrom(buf)
		if err != nil {
			select {
			case <-l.closedCh:
				return
			default:
			}
			if errors.Is(err, net.ErrClosed) {
				return
			}
			continue
		}
		if n > 0 && src != nil && !l.paused.Load() {
			ua, ok := src.(*net.UDPAddr)
			if ok && ua != nil {
				l.handleBeacon(conn, ua, buf[:n])
			}
		}
	}
}

func (l *lanDiscoverer) handleBeacon(rxConn net.PacketConn, src *net.UDPAddr, pkt []byte) {
	msgType, tsNano, udp4Port, udp6Port, senderPub, senderID, bodyLen, err := parseLANBeaconHeader(pkt)
	if err != nil || senderID == "" || senderID == l.daemon.SelfNodeID() {
		return
	}
	now := time.Now()
	skew := now.UnixNano() - tsNano
	if skew < 0 {
		skew = -skew
	}
	if skew > int64(lanBeaconMaxSkew) {
		return
	}

	// Verify TOFU-pinned peer public key BEFORE running Ed25519 signature verification!
	expectedPub, ok := l.daemon.lookupPeerPublicKey(senderID)
	if !ok || len(expectedPub) != ed25519.PublicKeySize || subtle.ConstantTimeCompare(senderPub, expectedPub) != 1 {
		return
	}
	if !ed25519.Verify(expectedPub, pkt[:bodyLen], pkt[bodyLen:]) {
		return
	}

	srcIP, ok := netip.AddrFromSlice(src.IP)
	if !ok {
		return
	}
	srcIP = srcIP.Unmap()
	if !srcIP.IsValid() || srcIP.IsUnspecified() || srcIP.IsMulticast() {
		return
	}
	// Reject global public Internet source IPs claiming to be LAN beacons (allow loopback, RFC1918, ULA, link-local)
	if !srcIP.IsLoopback() && !srcIP.IsPrivate() && !srcIP.IsLinkLocalUnicast() {
		return
	}

	targetPort := udp4Port
	zone := ""
	if srcIP.Is6() {
		targetPort = udp6Port
		if targetPort <= 0 {
			targetPort = udp4Port
		}
		if srcIP.IsLinkLocalUnicast() {
			zone = src.Zone
		}
	}
	if targetPort <= 0 || targetPort > 65535 {
		return
	}

	ipSlice := srcIP.AsSlice()
	peerQUICAddr := &net.UDPAddr{IP: ipSlice, Port: targetPort, Zone: zone}
	l.daemon.onVerifiedLANBeacon(senderID, peerQUICAddr)

	if msgType == lanBeaconTypeQuery {
		prev := l.replyAtNs.Load()
		nowNs := now.UnixNano()
		if nowNs-prev >= int64(80*time.Millisecond) && l.replyAtNs.CompareAndSwap(prev, nowNs) {
			if reply := l.makeSelfBeacon(lanBeaconTypeAnnounce); len(reply) > 0 {
				_, _ = rxConn.WriteTo(reply, &net.UDPAddr{IP: src.IP, Port: l.port, Zone: src.Zone})
			}
		}
	}
}

func (d *Daemon) onVerifiedLANBeacon(peerID string, quicAddr *net.UDPAddr) {
	if quicAddr == nil || d.magicsock == nil {
		return
	}
	epStr := quicAddr.String()

	d.stateMu.Lock()
	peer, exists := d.peers[peerID]
	conflict := d.peerKeyConflict[peerID]
	selfNAT := d.selfNAT
	if !exists || conflict || peer.PendingApproval {
		d.stateMu.Unlock()
		return
	}
	wasOnline := peer.Online
	hasEP := false
	for _, ep := range peer.Endpoints {
		if ep.Addr == epStr {
			hasEP = true
			break
		}
	}
	if !hasEP {
		peer.Endpoints = append([]proto.CandidateEndpoint{{Addr: epStr, Kind: "lan"}}, peer.Endpoints...)
	}
	if !peer.Online {
		peer.Online = true
	}
	d.peers[peerID] = peer
	d.stateMu.Unlock()
	if !hasEP || !wasOnline {
		d.publishDaemonStatusChange()
	}

	// Fire an immediate signed SMDC Disco PING directly to the verified LAN address so
	// VerifiedUDPAddr resolves in <5ms (1x LAN RTT) even with sshmon-server completely offline!
	nonce := d.magicsock.registerSentNonce(peerID)
	ping := d.magicsock.buildDiscoPacket(discoTypePing, nonce, time.Now().UnixNano())
	_, _ = d.magicsock.writePrimaryUDP(ping, quicAddr)
	_ = selfNAT
}
