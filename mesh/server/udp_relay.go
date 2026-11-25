package server

import (
	"context"
	"crypto/hmac"
	"crypto/sha256"
	"encoding/base64"
	"encoding/binary"
	"errors"
	"fmt"
	"net"
	"sync"
	"sync/atomic"
	"time"
)

const (
	udpRelayMagic        = "SMUR"
	udpRelayVersion      = byte(1)
	udpRelayTypeRegister = byte(1)
	udpRelayTypePong     = byte(2)
	udpRelayTypeData     = byte(3)
	udpRelayTokenSize    = 24 // [8B expUnixBE][16B HMAC-SHA256 truncated]
	udpRelayPeerTTL      = 65 * time.Second
	udpRelayTokenTTL     = 2 * time.Hour
)

type udpRelayPeer struct {
	addr     *net.UDPAddr
	userID   string
	kbpsCap  int
	lastSeen time.Time
}

// UDPRelayServer implements a stateless-auth, zero-knowledge high-speed UDP packet switch ("SMUR")
// that avoids outer TLS and TCP-over-TCP head-of-line blocking, while transparently bridging with
// the WebSocket RelayHub (/relay) for mixed or UDP-blocked clients.
type UDPRelayServer struct {
	srv      *Server
	conn     *net.UDPConn
	hmacKey  []byte
	closedCh chan struct{}
	once     sync.Once

	mu       sync.RWMutex
	peers    map[string]*udpRelayPeer
	userMeta map[string]cachedNodeOwner // nodeID -> owner userID + kbpsCap

	bytesForwarded atomic.Int64
}

type cachedNodeOwner struct {
	userID    string
	kbpsCap   int
	expiresAt time.Time
}

func StartUDPRelay(srv *Server, listenIP string, port int) (*UDPRelayServer, error) {
	if port < 0 {
		return nil, nil
	}
	var ip net.IP
	if listenIP != "" {
		ip = net.ParseIP(listenIP)
	}
	conn, err := net.ListenUDP("udp", &net.UDPAddr{IP: ip, Port: port})
	if err != nil {
		return nil, fmt.Errorf("listen udp relay port %d: %w", port, err)
	}
	_ = conn.SetReadBuffer(4 * 1024 * 1024)
	_ = conn.SetWriteBuffer(4 * 1024 * 1024)

	key := make([]byte, 32)
	if srv != nil && len(srv.serverPrivKey) >= 32 {
		copy(key, srv.serverPrivKey[:32])
	}

	u := &UDPRelayServer{
		srv:      srv,
		conn:     conn,
		hmacKey:  key,
		closedCh: make(chan struct{}),
		peers:    make(map[string]*udpRelayPeer),
		userMeta: make(map[string]cachedNodeOwner),
	}
	go u.serveLoop()
	go u.gcLoop()
	return u, nil
}

func (u *UDPRelayServer) Port() int {
	if u == nil || u.conn == nil {
		return 0
	}
	if ua, ok := u.conn.LocalAddr().(*net.UDPAddr); ok {
		return ua.Port
	}
	return 0
}

func (u *UDPRelayServer) Close() error {
	if u == nil {
		return nil
	}
	var err error
	u.once.Do(func() {
		close(u.closedCh)
		if u.conn != nil {
			err = u.conn.Close()
		}
	})
	return err
}

func (u *UDPRelayServer) ActiveSessions() int {
	if u == nil {
		return 0
	}
	now := time.Now()
	u.mu.RLock()
	count := 0
	for _, p := range u.peers {
		if now.Sub(p.lastSeen) <= udpRelayPeerTTL {
			count++
		}
	}
	u.mu.RUnlock()
	return count
}

func (u *UDPRelayServer) BytesForwarded() int64 {
	if u == nil {
		return 0
	}
	return u.bytesForwarded.Load()
}

func (u *UDPRelayServer) DisconnectNode(nodeID string) {
	if u == nil {
		return
	}
	u.mu.Lock()
	delete(u.peers, nodeID)
	delete(u.userMeta, nodeID)
	u.mu.Unlock()
}

func (u *UDPRelayServer) DisconnectUserNodes(userID string) {
	if u == nil {
		return
	}
	u.mu.Lock()
	for id, p := range u.peers {
		if p.userID == userID {
			delete(u.peers, id)
		}
	}
	for id, m := range u.userMeta {
		if m.userID == userID {
			delete(u.userMeta, id)
		}
	}
	u.mu.Unlock()
}

func (u *UDPRelayServer) computeTokenMAC(nodeID string, expUnix uint64) [16]byte {
	mac := hmac.New(sha256.New, u.hmacKey)
	mac.Write([]byte("smur-v1|"))
	mac.Write([]byte(nodeID))
	mac.Write([]byte("|"))
	var expBuf [8]byte
	binary.BigEndian.PutUint64(expBuf[:], expUnix)
	mac.Write(expBuf[:])
	sum := mac.Sum(nil)
	var out [16]byte
	copy(out[:], sum[:16])
	return out
}

// IssueToken creates a compact base64url HMAC token binding nodeID to a 2-hour expiry window.
func (u *UDPRelayServer) IssueToken(nodeID string, now time.Time) string {
	if u == nil || nodeID == "" {
		return ""
	}
	exp := uint64(now.Add(udpRelayTokenTTL).Unix())
	var raw [udpRelayTokenSize]byte
	binary.BigEndian.PutUint64(raw[0:8], exp)
	tag := u.computeTokenMAC(nodeID, exp)
	copy(raw[8:24], tag[:])
	return base64.RawURLEncoding.EncodeToString(raw[:])
}

func (u *UDPRelayServer) verifyToken(nodeID string, raw []byte, now time.Time) bool {
	if len(raw) != udpRelayTokenSize || nodeID == "" {
		return false
	}
	exp := binary.BigEndian.Uint64(raw[0:8])
	if int64(exp) < now.Unix() {
		return false
	}
	expected := u.computeTokenMAC(nodeID, exp)
	return hmac.Equal(raw[8:24], expected[:])
}

func (u *UDPRelayServer) resolveOwnerMeta(nodeID string, now time.Time) (string, int, bool) {
	u.mu.RLock()
	cached, ok := u.userMeta[nodeID]
	u.mu.RUnlock()
	if ok && now.Before(cached.expiresAt) {
		return cached.userID, cached.kbpsCap, true
	}
	if u.srv == nil || u.srv.db == nil {
		return "", 0, false
	}
	var node NodeModel
	if err := u.srv.db.Select("id", "owner_user_id", "pending_approval").First(&node, "id = ?", nodeID).Error; err != nil || node.PendingApproval {
		return "", 0, false
	}
	var user UserModel
	if err := u.srv.db.Select("id", "disabled", "relay_kbps_cap").First(&user, "id = ?", node.OwnerUserID).Error; err != nil || user.Disabled {
		return "", 0, false
	}
	u.mu.Lock()
	u.userMeta[nodeID] = cachedNodeOwner{
		userID:    user.ID,
		kbpsCap:   user.RelayKbpsCap,
		expiresAt: now.Add(30 * time.Second),
	}
	u.mu.Unlock()
	return user.ID, user.RelayKbpsCap, true
}

// ForwardToUDP sends a zero-knowledge payload directly to dstNodeID over UDP if registered & fresh.
func (u *UDPRelayServer) ForwardToUDP(srcNodeID, dstNodeID string, payload []byte) bool {
	if u == nil || u.conn == nil || len(srcNodeID) == 0 || len(srcNodeID) > relayNodeIDHeaderLen {
		return false
	}
	now := time.Now()
	u.mu.RLock()
	peer := u.peers[dstNodeID]
	var dstAddr *net.UDPAddr
	if peer != nil && now.Sub(peer.lastSeen) <= udpRelayPeerTTL {
		dstAddr = peer.addr
	}
	u.mu.RUnlock()
	if dstAddr == nil {
		return false
	}

	const hdrLen = 6 + relayNodeIDHeaderLen
	var stackBuf [hdrLen + 1600]byte
	var frame []byte
	if hdrLen+len(payload) <= len(stackBuf) {
		frame = stackBuf[:hdrLen+len(payload)]
		clear(frame[6:hdrLen])
	} else {
		frame = make([]byte, hdrLen+len(payload))
	}
	copy(frame[0:4], udpRelayMagic)
	frame[4] = udpRelayVersion
	frame[5] = udpRelayTypeData
	copy(frame[6:hdrLen], srcNodeID)
	copy(frame[hdrLen:], payload)

	if _, err := u.conn.WriteToUDP(frame, dstAddr); err != nil {
		return false
	}
	u.bytesForwarded.Add(int64(len(payload)))
	return true
}

func (u *UDPRelayServer) serveLoop() {
	buf := make([]byte, 4096)
	for {
		n, src, err := u.conn.ReadFromUDP(buf)
		if err != nil {
			select {
			case <-u.closedCh:
				return
			default:
			}
			if errors.Is(err, net.ErrClosed) {
				return
			}
			continue
		}
		if n < 6 || src == nil || string(buf[0:4]) != udpRelayMagic || buf[4] != udpRelayVersion {
			continue
		}
		u.handlePacket(src, buf[:n])
	}
}

func (u *UDPRelayServer) handlePacket(src *net.UDPAddr, pkt []byte) {
	now := time.Now()
	switch pkt[5] {
	case udpRelayTypeRegister:
		const expectedLen = 6 + relayNodeIDHeaderLen + udpRelayTokenSize
		if len(pkt) < expectedLen {
			return
		}
		srcNodeID := parsePaddedNodeID(pkt[6 : 6+relayNodeIDHeaderLen])
		if !u.verifyToken(srcNodeID, pkt[6+relayNodeIDHeaderLen:expectedLen], now) {
			return
		}
		userID, kbpsCap, ok := u.resolveOwnerMeta(srcNodeID, now)
		if !ok {
			return
		}
		addrCopy := &net.UDPAddr{IP: append(net.IP(nil), src.IP...), Port: src.Port, Zone: src.Zone}
		u.mu.Lock()
		u.peers[srcNodeID] = &udpRelayPeer{
			addr:     addrCopy,
			userID:   userID,
			kbpsCap:  kbpsCap,
			lastSeen: now,
		}
		u.mu.Unlock()

		var pong [14]byte
		copy(pong[0:4], udpRelayMagic)
		pong[4] = udpRelayVersion
		pong[5] = udpRelayTypePong
		binary.BigEndian.PutUint64(pong[6:14], uint64(now.UnixNano()))
		_, _ = u.conn.WriteToUDP(pong[:], src)

	case udpRelayTypeData:
		const hdrLen = 6 + relayNodeIDHeaderLen + relayNodeIDHeaderLen + udpRelayTokenSize
		if len(pkt) <= hdrLen {
			return
		}
		srcNodeID := parsePaddedNodeID(pkt[6 : 6+relayNodeIDHeaderLen])
		dstNodeID := parsePaddedNodeID(pkt[6+relayNodeIDHeaderLen : 6+relayNodeIDHeaderLen*2])
		if srcNodeID == "" || dstNodeID == "" || srcNodeID == dstNodeID {
			return
		}
		if !u.verifyToken(srcNodeID, pkt[6+relayNodeIDHeaderLen*2:hdrLen], now) {
			return
		}
		if u.srv == nil || u.srv.relay == nil || !u.srv.relay.isAuthorizedFast(srcNodeID, dstNodeID, now.UTC()) {
			return
		}
		userID, kbpsCap, ok := u.resolveOwnerMeta(srcNodeID, now)
		if !ok {
			return
		}

		// Keep sender's UDP mapping warm even on pure data flow
		u.mu.Lock()
		if existing, exists := u.peers[srcNodeID]; exists && existing.addr.Port == src.Port && existing.addr.IP.Equal(src.IP) {
			existing.lastSeen = now
		} else {
			u.peers[srcNodeID] = &udpRelayPeer{
				addr:     &net.UDPAddr{IP: append(net.IP(nil), src.IP...), Port: src.Port, Zone: src.Zone},
				userID:   userID,
				kbpsCap:  kbpsCap,
				lastSeen: now,
			}
		}
		u.mu.Unlock()

		payload := pkt[hdrLen:]
		if lim := u.srv.relay.getLimiter(userID, kbpsCap); lim != nil {
			ctx, cancel := context.WithTimeout(context.Background(), 150*time.Millisecond)
			waitErr := lim.WaitN(ctx, len(payload))
			cancel()
			if waitErr != nil {
				return
			}
		}

		// Prefer pure UDP -> UDP forwarding; transparently bridge to WSS /relay if destination is UDP-blocked or older client!
		if u.ForwardToUDP(srcNodeID, dstNodeID, payload) {
			return
		}
		_ = u.srv.relay.ForwardFromUDP(srcNodeID, dstNodeID, payload)
	}
}

func (u *UDPRelayServer) gcLoop() {
	ticker := time.NewTicker(30 * time.Second)
	defer ticker.Stop()
	for {
		select {
		case <-u.closedCh:
			return
		case <-ticker.C:
			now := time.Now()
			u.mu.Lock()
			for id, p := range u.peers {
				if now.Sub(p.lastSeen) > udpRelayPeerTTL {
					delete(u.peers, id)
				}
			}
			for id, m := range u.userMeta {
				if now.After(m.expiresAt) {
					delete(u.userMeta, id)
				}
			}
			u.mu.Unlock()
		}
	}
}
