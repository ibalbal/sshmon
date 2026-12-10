package server

import (
	"crypto/hmac"
	"crypto/sha256"
	"encoding/base64"
	"encoding/binary"
	"errors"
	"fmt"
	"hash"
	"net"
	"runtime"
	"sync"
	"sync/atomic"
	"time"
)

const (
	udpRelayMagic                  = "SMUR"
	udpRelayVersion                = byte(1)
	udpRelayTypeRegister           = byte(1)
	udpRelayTypePong               = byte(2)
	udpRelayTypeData               = byte(3)
	udpRelayTypeClientFrag         = byte(4)
	udpRelayTypeServerFrag         = byte(5)
	udpRelayTokenSize              = 24 // [8B expUnixBE][16B HMAC-SHA256 truncated]
	udpRelayPeerTTL                = 65 * time.Second
	udpRelayTokenTTL               = 2 * time.Hour
	udpRelayMaxInnerPayload        = 1120 // keeps outer IPv4/IPv6 UDP <= 1280B across PPPoE/GTP/VPN tunnels
	udpRelayMaxSinglePacketPayload = 1360 // max unfragmented inner DATA payload for PMTU-confirmed peers
	udpRelayPMTUTag                = "PMTU"
	udpRelayPMTUFlagProbe          = byte(0x01)
	udpRelayPMTUFlagConfirm        = byte(0x02)
	udpRelayPMTUHeaderLen          = 7 // 4B "PMTU" + 2B capBE + 1B flags
	udpRelayMaxFrags               = 8
	udpRelayMaxReassembled         = 4096
	udpRelayWorkerQueueSize        = 512

	ownerMetaTTL      = 30 * time.Second
	ownerMetaSWRLead  = 5 * time.Second
	ownerMetaSWRGrace = 5 * time.Second
	ownerMetaMaxAsync = 4
)

type pooledHMAC struct {
	h   hash.Hash
	msg [160]byte
	sum [sha256.Size]byte
}

type udpRelayPeer struct {
	addr            *net.UDPAddr
	userID          string
	kbpsCap         int
	lastSeenNs      atomic.Int64
	maxInnerPayload atomic.Int32 // defaults to udpRelayMaxInnerPayload (1120) until client confirms PMTU
}

type cachedNodeOwner struct {
	userID        string
	kbpsCap       int
	refreshAt     time.Time
	softExpiresAt time.Time
	hardExpiresAt time.Time
	generation    uint64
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

	mu             sync.RWMutex
	peers          map[string]*udpRelayPeer
	userMeta       map[string]cachedNodeOwner // nodeID -> owner userID + kbpsCap
	metaRefreshing map[string]uint64
	metaGen        uint64
	metaClosed     bool
	metaSem        chan struct{}

	macPool        sync.Pool // *pooledHMAC
	limiters       sync.Map  // userID -> *atomicTokenBucket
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
		srv:            srv,
		conn:           conn,
		hmacKey:        key,
		closedCh:       make(chan struct{}),
		workerChs:      chs,
		peers:          make(map[string]*udpRelayPeer),
		userMeta:       make(map[string]cachedNodeOwner),
		metaRefreshing: make(map[string]uint64),
		metaSem:        make(chan struct{}, ownerMetaMaxAsync),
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
		u.mu.Lock()
		u.metaClosed = true
		u.metaGen++
		clear(u.userMeta)
		clear(u.metaRefreshing)
		u.mu.Unlock()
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
	u.metaGen++
	delete(u.userMeta, nodeID)
	delete(u.metaRefreshing, nodeID)
	u.mu.Unlock()
}

func (u *UDPRelayServer) UpdateUserLimiter(userID string, kbpsCap int) {
	if u == nil || userID == "" {
		return
	}
	u.limiters.Store(userID, newAtomicTokenBucket(kbpsCap))
	u.mu.Lock()
	u.metaGen++
	for id, m := range u.userMeta {
		if m.userID == userID {
			m.kbpsCap = kbpsCap
			m.generation = u.metaGen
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
	u.metaGen++
	delete(u.peers, nodeID)
	delete(u.userMeta, nodeID)
	delete(u.metaRefreshing, nodeID)
	u.mu.Unlock()
}

func (u *UDPRelayServer) DisconnectUserNodes(userID string) {
	if u == nil {
		return
	}
	u.limiters.Delete(userID)
	u.mu.Lock()
	u.metaGen++
	for id, p := range u.peers {
		if p.userID == userID {
			delete(u.peers, id)
		}
	}
	for id, m := range u.userMeta {
		if m.userID == userID {
			delete(u.userMeta, id)
			delete(u.metaRefreshing, id)
		}
	}
	u.mu.Unlock()
}

func (u *UDPRelayServer) computeTokenMAC(nodeID string, expUnix uint64) [16]byte {
	var ph *pooledHMAC
	if v := u.macPool.Get(); v != nil {
		ph = v.(*pooledHMAC)
		ph.h.Reset()
	} else {
		ph = &pooledHMAC{h: hmac.New(sha256.New, u.hmacKey)}
	}
	const prefix = "smur-v1|"
	need := len(prefix) + len(nodeID) + 1 + 8
	if need <= len(ph.msg) {
		n := copy(ph.msg[:], prefix)
		n += copy(ph.msg[n:], nodeID)
		ph.msg[n] = '|'
		n++
		binary.BigEndian.PutUint64(ph.msg[n:n+8], expUnix)
		n += 8
		_, _ = ph.h.Write(ph.msg[:n])
	} else {
		_, _ = ph.h.Write([]byte(prefix))
		_, _ = ph.h.Write([]byte(nodeID))
		_, _ = ph.h.Write([]byte("|"))
		var expBuf [8]byte
		binary.BigEndian.PutUint64(expBuf[:], expUnix)
		_, _ = ph.h.Write(expBuf[:])
	}
	sum := ph.h.Sum(ph.sum[:0])
	var out [16]byte
	copy(out[:], sum[:16])
	u.macPool.Put(ph)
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

func makeCachedNodeOwner(userID string, kbpsCap int, now time.Time, gen uint64) cachedNodeOwner {
	soft := now.Add(ownerMetaTTL)
	return cachedNodeOwner{
		userID:        userID,
		kbpsCap:       kbpsCap,
		refreshAt:     soft.Add(-ownerMetaSWRLead),
		softExpiresAt: soft,
		hardExpiresAt: soft.Add(ownerMetaSWRGrace),
		generation:    gen,
	}
}

func (u *UDPRelayServer) fetchOwnerMetaDB(nodeID string) (string, int, bool) {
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
	return user.ID, user.RelayKbpsCap, true
}

func (u *UDPRelayServer) scheduleOwnerMetaRefresh(nodeID string, startGen uint64, reqNow time.Time) {
	if u.srv == nil || u.srv.db == nil || u.metaSem == nil {
		return
	}
	u.mu.Lock()
	if u.metaClosed || u.metaGen != startGen {
		u.mu.Unlock()
		return
	}
	if _, busy := u.metaRefreshing[nodeID]; busy {
		u.mu.Unlock()
		return
	}
	select {
	case u.metaSem <- struct{}{}:
	default:
		u.mu.Unlock()
		return
	}
	if u.metaRefreshing == nil {
		u.metaRefreshing = make(map[string]uint64)
	}
	u.metaRefreshing[nodeID] = startGen
	u.wg.Add(1)
	u.mu.Unlock()

	go func() {
		defer u.wg.Done()
		defer func() { <-u.metaSem }()
		defer func() {
			u.mu.Lock()
			if u.metaRefreshing[nodeID] == startGen {
				delete(u.metaRefreshing, nodeID)
			}
			u.mu.Unlock()
		}()
		select {
		case <-u.closedCh:
			return
		default:
		}
		refreshNow := time.Now()
		if reqNow.After(refreshNow) {
			refreshNow = reqNow
		}
		userID, kbpsCap, ok := u.fetchOwnerMetaDB(nodeID)
		u.mu.Lock()
		defer u.mu.Unlock()
		if u.metaClosed || u.metaGen != startGen {
			// Node/user invalidated or limiter updated mid-query; discard stale result.
			return
		}
		if !ok {
			delete(u.userMeta, nodeID)
			delete(u.peers, nodeID)
			return
		}
		u.userMeta[nodeID] = makeCachedNodeOwner(userID, kbpsCap, refreshNow, startGen)
		if p := u.peers[nodeID]; p != nil {
			p.userID = userID
			p.kbpsCap = kbpsCap
		}
	}()
}

func (u *UDPRelayServer) resolveOwnerMeta(nodeID string, now time.Time) (string, int, bool) {
	u.mu.RLock()
	closed := u.metaClosed
	startGen := u.metaGen
	cached, ok := u.userMeta[nodeID]
	u.mu.RUnlock()
	if closed {
		return "", 0, false
	}
	if ok {
		if now.Before(cached.refreshAt) {
			return cached.userID, cached.kbpsCap, true
		}
		if now.Before(cached.hardExpiresAt) {
			u.scheduleOwnerMetaRefresh(nodeID, startGen, now)
			return cached.userID, cached.kbpsCap, true
		}
	}
	userID, kbpsCap, okDB := u.fetchOwnerMetaDB(nodeID)
	if !okDB {
		if ok {
			u.mu.Lock()
			delete(u.userMeta, nodeID)
			u.mu.Unlock()
		}
		return "", 0, false
	}
	u.mu.Lock()
	if u.metaClosed || u.metaGen != startGen {
		u.mu.Unlock()
		return "", 0, false
	}
	if u.userMeta == nil {
		u.userMeta = make(map[string]cachedNodeOwner)
	}
	u.userMeta[nodeID] = makeCachedNodeOwner(userID, kbpsCap, now, startGen)
	u.mu.Unlock()
	return userID, kbpsCap, true
}

func (u *UDPRelayServer) lookupFreshPeer(dstNodeID string, nowNs int64) (*net.UDPAddr, int) {
	cutoff := nowNs - int64(udpRelayPeerTTL)
	u.mu.RLock()
	peer := u.peers[dstNodeID]
	var dstAddr *net.UDPAddr
	maxInner := udpRelayMaxInnerPayload
	if peer != nil && peer.lastSeenNs.Load() >= cutoff {
		dstAddr = peer.addr
		if c := int(peer.maxInnerPayload.Load()); c > maxInner && c <= udpRelayMaxSinglePacketPayload {
			maxInner = c
		}
	}
	u.mu.RUnlock()
	return dstAddr, maxInner
}

func (u *UDPRelayServer) lookupFreshPeerAddr(dstNodeID string, nowNs int64) *net.UDPAddr {
	dstAddr, _ := u.lookupFreshPeer(dstNodeID, nowNs)
	return dstAddr
}

// ForwardToUDP sends a zero-knowledge payload directly to dstNodeID over UDP if registered & fresh.
// Payloads up to the destination peer's confirmed single-packet cap (default 1120B; up to 1360B after
// bidirectional PMTU confirmation) are emitted as one SMUR DATA frame; larger payloads are sliced into
// <= 1120B ServerFrag frames so outer IPv4/IPv6 UDP stays <= 1280B on strict tunnels.
func (u *UDPRelayServer) ForwardToUDP(srcNodeID, dstNodeID string, payload []byte) bool {
	if u == nil || u.conn == nil || len(srcNodeID) == 0 || len(srcNodeID) > relayNodeIDHeaderLen || len(payload) == 0 {
		return false
	}
	dstAddr, maxInner := u.lookupFreshPeer(dstNodeID, time.Now().UnixNano())
	if dstAddr == nil {
		return false
	}
	if len(payload) > maxInner {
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
	var stackBuf [hdrLen + udpRelayMaxSinglePacketPayload]byte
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

func (u *UDPRelayServer) touchSenderMapping(srcNodeID, userID string, kbpsCap int, src *net.UDPAddr, nowNs int64) *udpRelayPeer {
	u.mu.RLock()
	existing := u.peers[srcNodeID]
	sameAddr := existing != nil && existing.addr.Port == src.Port && existing.addr.IP.Equal(src.IP) && existing.addr.Zone == src.Zone
	u.mu.RUnlock()
	if sameAddr {
		existing.lastSeenNs.Store(nowNs)
		return existing
	}
	// Fresh NAT IP:port starts conservatively at 1120B until client re-confirms bidirectional PMTU.
	p := &udpRelayPeer{
		addr:    &net.UDPAddr{IP: append(net.IP(nil), src.IP...), Port: src.Port, Zone: src.Zone},
		userID:  userID,
		kbpsCap: kbpsCap,
	}
	p.lastSeenNs.Store(nowNs)
	p.maxInnerPayload.Store(udpRelayMaxInnerPayload)
	u.mu.Lock()
	u.peers[srcNodeID] = p
	u.mu.Unlock()
	return p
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
		peer := u.touchSenderMapping(srcNodeID, userID, kbpsCap, src, nowNs)

		// Optional backwards-compatible PMTU probe/confirm trailer (ignored by v1 servers; plain 66B REGISTER stays v1-identical).
		if len(pkt) >= expectedLen+udpRelayPMTUHeaderLen &&
			pkt[expectedLen] == 'P' && pkt[expectedLen+1] == 'M' &&
			pkt[expectedLen+2] == 'T' && pkt[expectedLen+3] == 'U' {
			reqCap := int(binary.BigEndian.Uint16(pkt[expectedLen+4 : expectedLen+6]))
			flags := pkt[expectedLen+6]
			if flags&udpRelayPMTUFlagConfirm != 0 {
				if reqCap < udpRelayMaxInnerPayload {
					reqCap = udpRelayMaxInnerPayload
				} else if reqCap > udpRelayMaxSinglePacketPayload {
					reqCap = udpRelayMaxSinglePacketPayload
				}
				if peer != nil {
					peer.maxInnerPayload.Store(int32(reqCap))
				}
			}
			const clientDataHdrLen = 6 + relayNodeIDHeaderLen*2 + udpRelayTokenSize
			const serverDataHdrLen = 6 + relayNodeIDHeaderLen
			// Require authenticated probe >= C->S DATA frame size for reqCap so response (42+cap) < request (102+cap), preventing UDP amplification.
			if flags&udpRelayPMTUFlagProbe != 0 &&
				reqCap >= udpRelayMaxInnerPayload && reqCap <= udpRelayMaxSinglePacketPayload &&
				len(pkt) >= clientDataHdrLen+reqCap {
				var pongBuf [serverDataHdrLen + udpRelayMaxSinglePacketPayload]byte
				pong := pongBuf[:serverDataHdrLen+reqCap]
				copy(pong[0:4], udpRelayMagic)
				pong[4] = udpRelayVersion
				pong[5] = udpRelayTypePong
				binary.BigEndian.PutUint64(pong[6:14], uint64(nowNs))
				copy(pong[14:18], udpRelayPMTUTag)
				binary.BigEndian.PutUint16(pong[18:20], uint16(reqCap))
				_, _ = u.conn.WriteToUDP(pong, src)
				return
			}
		} else if len(pkt) == expectedLen && peer != nil {
			peer.maxInnerPayload.Store(udpRelayMaxInnerPayload)
		}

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
				if now.After(m.hardExpiresAt) {
					delete(u.userMeta, id)
				}
			}
			u.mu.Unlock()
		}
	}
}
