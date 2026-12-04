package server

import (
	"crypto/hmac"
	"crypto/sha256"
	"encoding/base64"
	"encoding/binary"
	"errors"
	"fmt"
	"net"
	"runtime"
	"sync"
	"sync/atomic"
	"time"
)

const (
	udpRelayMagic           = "SMUR"
	udpRelayVersion         = byte(1)
	udpRelayTypeRegister    = byte(1)
	udpRelayTypePong        = byte(2)
	udpRelayTypeData        = byte(3)
	udpRelayTypeClientFrag  = byte(4)
	udpRelayTypeServerFrag  = byte(5)
	udpRelayTokenSize       = 24 // [8B expUnixBE][16B HMAC-SHA256 truncated]
	udpRelayPeerTTL         = 65 * time.Second
	udpRelayTokenTTL        = 2 * time.Hour
	udpRelayMaxInnerPayload = 1120 // keeps outer IPv4/IPv6 UDP <= 1280B across PPPoE/GTP/VPN tunnels
	udpRelayMaxFrags        = 8
	udpRelayMaxReassembled  = 4096
	udpRelayWorkerQueueSize = 512
)

type udpRelayPeer struct {
	addr       *net.UDPAddr
	userID     string
	kbpsCap    int
	lastSeenNs atomic.Int64
}

type cachedNodeOwner struct {
	userID    string
	kbpsCap   int
	expiresAt time.Time
}

// atomicTokenBucket implements a lock-free GCRA / token-bucket rate limiter using a single
// atomic virtual finish timestamp (tatNs). Excess datagrams tail-drop in O(1) without sleeping.
type atomicTokenBucket struct {
	kbpsCap           int
	emissionPerByteNs float64
	burstTauNs        int64
	tatNs             atomic.Int64
}

func newAtomicTokenBucket(kbpsCap int) *atomicTokenBucket {
	if kbpsCap <= 0 {
		return &atomicTokenBucket{kbpsCap: kbpsCap}
	}
	bytesPerSec := (kbpsCap * 1000) / 8
	if bytesPerSec < 1024 {
		bytesPerSec = 1024
	}
	burstBytes := bytesPerSec
	if burstBytes < 64*1024 {
		burstBytes = 64 * 1024
	}
	emission := float64(time.Second) / float64(bytesPerSec)
	burstTau := int64(float64(burstBytes) * emission)
	if burstTau < int64(time.Millisecond) {
		burstTau = int64(time.Millisecond)
	}
	return &atomicTokenBucket{
		kbpsCap:           kbpsCap,
		emissionPerByteNs: emission,
		burstTauNs:        burstTau,
	}
}

func (b *atomicTokenBucket) AllowN(nowNs int64, nBytes int) bool {
	if b == nil || b.kbpsCap <= 0 || nBytes <= 0 {
		return true
	}
	costNs := int64(float64(nBytes) * b.emissionPerByteNs)
	if costNs <= 0 {
		costNs = 1
	}
	if costNs > b.burstTauNs {
		return false
	}
	for {
		tat := b.tatNs.Load()
		base := tat
		if nowNs > base {
			base = nowNs
		}
		if base-nowNs > b.burstTauNs-costNs {
			return false
		}
		if b.tatNs.CompareAndSwap(tat, base+costNs) {
			return true
		}
	}
}

type udpRelayJob struct {
	src *net.UDPAddr
	n   int
	buf [4096]byte
}

var udpRelayJobPool = sync.Pool{
	New: func() any {
		return &udpRelayJob{}
	},
}

type udpFragKey struct {
	src   string
	dst   string
	msgID uint16
}

type udpFragEntry struct {
	createdAt time.Time
	total     int
	gotMask   uint8
	totalSize int
	parts     [udpRelayMaxFrags][]byte
}

// udpFragAssembler is strictly worker-local (zero mutexes because packets from the same
// source IP:port hash to the same worker) and reassembles fragmented SMUR datagrams only
// when bridging UDP -> WSS /relay.
type udpFragAssembler struct {
	entries map[udpFragKey]*udpFragEntry
	ops     uint32
}

func (a *udpFragAssembler) push(src, dst string, msgID uint16, idx, cnt byte, slice []byte, now time.Time) []byte {
	if cnt <= 1 || cnt > udpRelayMaxFrags || idx >= cnt || len(slice) == 0 || len(slice) > udpRelayMaxInnerPayload {
		return nil
	}
	if a.entries == nil {
		a.entries = make(map[udpFragKey]*udpFragEntry, 16)
	}
	a.ops++
	if a.ops%32 == 0 || len(a.entries) >= 64 {
		for k, e := range a.entries {
			if now.Sub(e.createdAt) > 3*time.Second {
				delete(a.entries, k)
			}
		}
		if len(a.entries) >= 64 {
			for k := range a.entries {
				delete(a.entries, k)
				if len(a.entries) < 48 {
					break
				}
			}
		}
	}
	key := udpFragKey{src: src, dst: dst, msgID: msgID}
	ent, ok := a.entries[key]
	if !ok || ent.total != int(cnt) || now.Sub(ent.createdAt) > 3*time.Second {
		ent = &udpFragEntry{
			createdAt: now,
			total:     int(cnt),
		}
		a.entries[key] = ent
	}
	bit := uint8(1) << idx
	if ent.gotMask&bit == 0 {
		if ent.totalSize+len(slice) > udpRelayMaxReassembled {
			delete(a.entries, key)
			return nil
		}
		cp := make([]byte, len(slice))
		copy(cp, slice)
		ent.parts[idx] = cp
		ent.gotMask |= bit
		ent.totalSize += len(slice)
	}
	wantMask := uint8((uint16(1) << cnt) - 1)
	if ent.gotMask != wantMask {
		return nil
	}
	delete(a.entries, key)
	full := make([]byte, 0, ent.totalSize)
	for i := 0; i < int(cnt); i++ {
		full = append(full, ent.parts[i]...)
	}
	return full
}

// UDPRelayServer implements a stateless-auth, zero-knowledge high-speed multi-worker UDP packet switch ("SMUR")
// with lock-free per-user tail-drop rate limiting and <=1120B inner slice framing for 1280B MTU safety.
type UDPRelayServer struct {
	srv       *Server
	conn      *net.UDPConn
	hmacKey   []byte
	closedCh  chan struct{}
	once      sync.Once
	wg        sync.WaitGroup
	workerChs []chan *udpRelayJob

	mu       sync.RWMutex
	peers    map[string]*udpRelayPeer
	userMeta map[string]cachedNodeOwner // nodeID -> owner userID + kbpsCap

	limiters       sync.Map // userID -> *atomicTokenBucket
	fragSeq        atomic.Uint32
	bytesForwarded atomic.Int64
	droppedRateLim atomic.Int64
}

func defaultUDPRelayWorkers() int {
	n := runtime.GOMAXPROCS(0)
	if n < 4 {
		return 4
	}
	if n > 16 {
		return 16
	}
	return n
}

func StartUDPRelay(srv *Server, listenIP string, port int) (*UDPRelayServer, error) {
	var key []byte
	if srv != nil && len(srv.serverPrivKey) >= 32 {
		key = srv.serverPrivKey[:32]
	}
	return StartUDPRelayWithKey(srv, key, listenIP, port)
}

// StartUDPRelayWithKey starts a multi-worker SMUR UDP relay instance using the given 32-byte HMAC secret.
func StartUDPRelayWithKey(srv *Server, hmacSecret []byte, listenIP string, port int) (*UDPRelayServer, error) {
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
	if len(hmacSecret) >= 32 {
		copy(key, hmacSecret[:32])
	} else if len(hmacSecret) > 0 {
		copy(key, hmacSecret)
	}

	workers := defaultUDPRelayWorkers()
	chs := make([]chan *udpRelayJob, workers)
	for i := range chs {
		chs[i] = make(chan *udpRelayJob, udpRelayWorkerQueueSize)
	}

	u := &UDPRelayServer{
		srv:       srv,
		conn:      conn,
		hmacKey:   key,
		closedCh:  make(chan struct{}),
		workerChs: chs,
		peers:     make(map[string]*udpRelayPeer),
		userMeta:  make(map[string]cachedNodeOwner),
	}
	for i := 0; i < workers; i++ {
		u.wg.Add(1)
		go u.workerLoop(chs[i])
	}
	u.wg.Add(2)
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
		u.wg.Wait()
	})
	return err
}

func (u *UDPRelayServer) ActiveSessions() int {
	if u == nil {
		return 0
	}
	cutoff := time.Now().Add(-udpRelayPeerTTL).UnixNano()
	u.mu.RLock()
	count := 0
	for _, p := range u.peers {
		if p.lastSeenNs.Load() >= cutoff {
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

func (u *UDPRelayServer) RateLimitDrops() int64 {
	if u == nil {
		return 0
	}
	return u.droppedRateLim.Load()
}

func (u *UDPRelayServer) InvalidateNodeMeta(nodeID string) {
	if u == nil || nodeID == "" {
		return
	}
	u.mu.Lock()
	delete(u.userMeta, nodeID)
	u.mu.Unlock()
}

func (u *UDPRelayServer) UpdateUserLimiter(userID string, kbpsCap int) {
	if u == nil || userID == "" {
		return
	}
	u.limiters.Store(userID, newAtomicTokenBucket(kbpsCap))
	u.mu.Lock()
	for id, m := range u.userMeta {
		if m.userID == userID {
			m.kbpsCap = kbpsCap
			u.userMeta[id] = m
		}
	}
	for _, p := range u.peers {
		if p.userID == userID {
			p.kbpsCap = kbpsCap
		}
	}
	u.mu.Unlock()
}

func (u *UDPRelayServer) allowUserBytes(userID string, kbpsCap int, nowNs int64, nBytes int) bool {
	if kbpsCap <= 0 {
		return true
	}
	if cur, ok := u.limiters.Load(userID); ok {
		tb := cur.(*atomicTokenBucket)
		if tb.kbpsCap == kbpsCap {
			return tb.AllowN(nowNs, nBytes)
		}
	}
	next := newAtomicTokenBucket(kbpsCap)
	actual, _ := u.limiters.LoadOrStore(userID, next)
	tb := actual.(*atomicTokenBucket)
	if tb.kbpsCap != kbpsCap {
		u.limiters.Store(userID, next)
		tb = next
	}
	return tb.AllowN(nowNs, nBytes)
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
	u.limiters.Delete(userID)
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

func (u *UDPRelayServer) lookupFreshPeerAddr(dstNodeID string, nowNs int64) *net.UDPAddr {
	cutoff := nowNs - int64(udpRelayPeerTTL)
	u.mu.RLock()
	peer := u.peers[dstNodeID]
	var dstAddr *net.UDPAddr
	if peer != nil && peer.lastSeenNs.Load() >= cutoff {
		dstAddr = peer.addr
	}
	u.mu.RUnlock()
	return dstAddr
}

// ForwardToUDP sends a zero-knowledge payload directly to dstNodeID over UDP if registered & fresh,
// transparently slicing payloads > 1120B so outer IPv4/IPv6 UDP never exceeds 1280B.
func (u *UDPRelayServer) ForwardToUDP(srcNodeID, dstNodeID string, payload []byte) bool {
	if u == nil || u.conn == nil || len(srcNodeID) == 0 || len(srcNodeID) > relayNodeIDHeaderLen || len(payload) == 0 {
		return false
	}
	dstAddr := u.lookupFreshPeerAddr(dstNodeID, time.Now().UnixNano())
	if dstAddr == nil {
		return false
	}
	if len(payload) > udpRelayMaxInnerPayload {
		fragCnt := (len(payload) + udpRelayMaxInnerPayload - 1) / udpRelayMaxInnerPayload
		if fragCnt > udpRelayMaxFrags {
			return false
		}
		msgID := uint16(u.fragSeq.Add(1))
		chunkSize := (len(payload) + fragCnt - 1) / fragCnt
		offset := 0
		for idx := 0; idx < fragCnt; idx++ {
			end := offset + chunkSize
			if end > len(payload) || idx == fragCnt-1 {
				end = len(payload)
			}
			if !u.writeServerFrag(dstAddr, srcNodeID, msgID, byte(idx), byte(fragCnt), payload[offset:end]) {
				return false
			}
			offset = end
		}
		u.bytesForwarded.Add(int64(len(payload)))
		return true
	}

	const hdrLen = 6 + relayNodeIDHeaderLen
	var stackBuf [hdrLen + udpRelayMaxInnerPayload]byte
	frame := stackBuf[:hdrLen+len(payload)]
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

func (u *UDPRelayServer) writeServerFrag(dstAddr *net.UDPAddr, srcNodeID string, msgID uint16, fragIdx, fragCnt byte, slice []byte) bool {
	const hdrLen = 6 + relayNodeIDHeaderLen + 4
	if len(slice) == 0 || len(slice) > udpRelayMaxInnerPayload {
		return false
	}
	var stackBuf [hdrLen + udpRelayMaxInnerPayload]byte
	frame := stackBuf[:hdrLen+len(slice)]
	copy(frame[0:4], udpRelayMagic)
	frame[4] = udpRelayVersion
	frame[5] = udpRelayTypeServerFrag
	copy(frame[6:6+relayNodeIDHeaderLen], srcNodeID)
	binary.BigEndian.PutUint16(frame[6+relayNodeIDHeaderLen:6+relayNodeIDHeaderLen+2], msgID)
	frame[6+relayNodeIDHeaderLen+2] = fragIdx
	frame[6+relayNodeIDHeaderLen+3] = fragCnt
	copy(frame[hdrLen:], slice)
	_, err := u.conn.WriteToUDP(frame, dstAddr)
	return err == nil
}

func hashUDPAddrShard(src *net.UDPAddr, count int) int {
	if count <= 1 || src == nil {
		return 0
	}
	var h uint32 = 2166136261
	for _, b := range src.IP {
		h ^= uint32(b)
		h *= 16777619
	}
	h ^= uint32(src.Port & 0xff)
	h *= 16777619
	h ^= uint32((src.Port >> 8) & 0xff)
	h *= 16777619
	return int(h % uint32(count))
}

func (u *UDPRelayServer) serveLoop() {
	defer u.wg.Done()
	nWorkers := len(u.workerChs)
	for {
		job := udpRelayJobPool.Get().(*udpRelayJob)
		n, src, err := u.conn.ReadFromUDP(job.buf[:])
		if err != nil {
			udpRelayJobPool.Put(job)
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
		if n < 6 || src == nil || string(job.buf[0:4]) != udpRelayMagic || job.buf[4] != udpRelayVersion {
			udpRelayJobPool.Put(job)
			continue
		}
		job.n = n
		job.src = src
		shard := hashUDPAddrShard(src, nWorkers)
		select {
		case u.workerChs[shard] <- job:
		case <-u.closedCh:
			udpRelayJobPool.Put(job)
			return
		default:
			udpRelayJobPool.Put(job)
		}
	}
}

func (u *UDPRelayServer) workerLoop(ch <-chan *udpRelayJob) {
	defer u.wg.Done()
	var assembler udpFragAssembler
	for {
		select {
		case <-u.closedCh:
			return
		case job := <-ch:
			if job != nil {
				u.handlePacket(job.src, job.buf[:job.n], &assembler)
				job.src = nil
				udpRelayJobPool.Put(job)
			}
		}
	}
}

func (u *UDPRelayServer) touchSenderMapping(srcNodeID, userID string, kbpsCap int, src *net.UDPAddr, nowNs int64) {
	u.mu.RLock()
	existing := u.peers[srcNodeID]
	sameAddr := existing != nil && existing.addr.Port == src.Port && existing.addr.IP.Equal(src.IP) && existing.addr.Zone == src.Zone
	u.mu.RUnlock()
	if sameAddr {
		existing.lastSeenNs.Store(nowNs)
		return
	}
	p := &udpRelayPeer{
		addr:    &net.UDPAddr{IP: append(net.IP(nil), src.IP...), Port: src.Port, Zone: src.Zone},
		userID:  userID,
		kbpsCap: kbpsCap,
	}
	p.lastSeenNs.Store(nowNs)
	u.mu.Lock()
	u.peers[srcNodeID] = p
	u.mu.Unlock()
}

func (u *UDPRelayServer) handlePacket(src *net.UDPAddr, pkt []byte, assembler *udpFragAssembler) {
	now := time.Now()
	nowNs := now.UnixNano()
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
		u.touchSenderMapping(srcNodeID, userID, kbpsCap, src, nowNs)

		var pong [14]byte
		copy(pong[0:4], udpRelayMagic)
		pong[4] = udpRelayVersion
		pong[5] = udpRelayTypePong
		binary.BigEndian.PutUint64(pong[6:14], uint64(nowNs))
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
		u.touchSenderMapping(srcNodeID, userID, kbpsCap, src, nowNs)

		payload := pkt[hdrLen:]
		if !u.allowUserBytes(userID, kbpsCap, nowNs, len(payload)) {
			u.droppedRateLim.Add(1)
			return
		}
		if u.ForwardToUDP(srcNodeID, dstNodeID, payload) {
			return
		}
		_ = u.srv.relay.ForwardFromUDP(srcNodeID, dstNodeID, payload)

	case udpRelayTypeClientFrag:
		const hdrLen = 6 + relayNodeIDHeaderLen + relayNodeIDHeaderLen + udpRelayTokenSize + 4
		if len(pkt) <= hdrLen {
			return
		}
		srcNodeID := parsePaddedNodeID(pkt[6 : 6+relayNodeIDHeaderLen])
		dstNodeID := parsePaddedNodeID(pkt[6+relayNodeIDHeaderLen : 6+relayNodeIDHeaderLen*2])
		if srcNodeID == "" || dstNodeID == "" || srcNodeID == dstNodeID {
			return
		}
		tokEnd := 6 + relayNodeIDHeaderLen*2 + udpRelayTokenSize
		if !u.verifyToken(srcNodeID, pkt[6+relayNodeIDHeaderLen*2:tokEnd], now) {
			return
		}
		if u.srv == nil || u.srv.relay == nil || !u.srv.relay.isAuthorizedFast(srcNodeID, dstNodeID, now.UTC()) {
			return
		}
		userID, kbpsCap, ok := u.resolveOwnerMeta(srcNodeID, now)
		if !ok {
			return
		}
		u.touchSenderMapping(srcNodeID, userID, kbpsCap, src, nowNs)

		msgID := binary.BigEndian.Uint16(pkt[tokEnd : tokEnd+2])
		fragIdx := pkt[tokEnd+2]
		fragCnt := pkt[tokEnd+3]
		slice := pkt[hdrLen:]
		if fragCnt <= 1 || fragCnt > udpRelayMaxFrags || fragIdx >= fragCnt || len(slice) > udpRelayMaxInnerPayload {
			return
		}
		if !u.allowUserBytes(userID, kbpsCap, nowNs, len(slice)) {
			u.droppedRateLim.Add(1)
			return
		}
		if dstAddr := u.lookupFreshPeerAddr(dstNodeID, nowNs); dstAddr != nil {
			if u.writeServerFrag(dstAddr, srcNodeID, msgID, fragIdx, fragCnt, slice) {
				u.bytesForwarded.Add(int64(len(slice)))
				return
			}
		}
		if assembler != nil {
			if full := assembler.push(srcNodeID, dstNodeID, msgID, fragIdx, fragCnt, slice, now); len(full) > 0 {
				_ = u.srv.relay.ForwardFromUDP(srcNodeID, dstNodeID, full)
			}
		}
	}
}

func (u *UDPRelayServer) gcLoop() {
	defer u.wg.Done()
	ticker := time.NewTicker(30 * time.Second)
	defer ticker.Stop()
	for {
		select {
		case <-u.closedCh:
			return
		case <-ticker.C:
			now := time.Now()
			cutoff := now.Add(-udpRelayPeerTTL).UnixNano()
			u.mu.Lock()
			for id, p := range u.peers {
				if p.lastSeenNs.Load() < cutoff {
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
