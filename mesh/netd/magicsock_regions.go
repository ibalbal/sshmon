package netd

import (
	"context"
	"encoding/base64"
	"net"
	"net/url"
	"strconv"
	"strings"
	"sync/atomic"
	"time"

	"sshmon/mesh/conn/bypass"

	"sshmon/mesh/proto"
)

const clientFragSlotCount = 256

type clientFragKey struct {
	srcNodeID string
	msgID     uint16
}

type clientFragBucket struct {
	srcNodeID string
	msgID     uint16
	fragCnt   byte
	gotMask   uint8
	totalLen  int
	createdAt time.Time
	parts     [udpRelayMaxFrags][]byte
}

func (b *clientFragBucket) resetKeepBuffers() {
	b.srcNodeID = ""
	b.msgID = 0
	b.fragCnt = 0
	b.gotMask = 0
	b.totalLen = 0
	b.createdAt = time.Time{}
	for i := range b.parts {
		if b.parts[i] != nil {
			b.parts[i] = b.parts[i][:0]
		}
	}
}

type clientFragReassembler struct {
	slots [clientFragSlotCount]clientFragBucket
	index map[clientFragKey]int
	next  int
}

func (a *clientFragReassembler) clearSlot(slotIdx int) {
	b := &a.slots[slotIdx]
	if b.fragCnt != 0 && a.index != nil {
		key := clientFragKey{srcNodeID: b.srcNodeID, msgID: b.msgID}
		if cur, ok := a.index[key]; ok && cur == slotIdx {
			delete(a.index, key)
		}
	}
	b.resetKeepBuffers()
}

func (a *clientFragReassembler) push(srcNodeID string, msgID uint16, fragIdx, fragCnt byte, slice []byte, now time.Time) []byte {
	out, _ := a.pushWithPool(srcNodeID, msgID, fragIdx, fragCnt, slice, now, false)
	return out
}

// pushWithPool reassembles fragmented SMUR payloads while reusing per-slot fragment buffers
// and an O(1) lookup index. When usePool is true and the reassembled frame fits within
// pooledPacketSize, the returned slice is backed by rxPacketBufPool.
func (a *clientFragReassembler) pushWithPool(srcNodeID string, msgID uint16, fragIdx, fragCnt byte, slice []byte, now time.Time, usePool bool) ([]byte, *[]byte) {
	if fragCnt <= 1 || fragCnt > udpRelayMaxFrags || fragIdx >= fragCnt || len(slice) == 0 || len(slice) > udpRelayMaxInnerPayload {
		return nil, nil
	}
	const ttl = 3 * time.Second
	if a.index == nil {
		a.index = make(map[clientFragKey]int, 32)
	}
	key := clientFragKey{srcNodeID: srcNodeID, msgID: msgID}
	idx := -1
	if cur, ok := a.index[key]; ok {
		b := &a.slots[cur]
		if b.fragCnt != 0 && b.msgID == msgID && b.srcNodeID == srcNodeID && now.Sub(b.createdAt) <= ttl {
			if b.fragCnt != fragCnt {
				return nil, nil
			}
			idx = cur
		} else {
			a.clearSlot(cur)
		}
	}
	if idx < 0 {
		idx = a.next
		a.next = (a.next + 1) % len(a.slots)
		a.clearSlot(idx)
		b := &a.slots[idx]
		b.srcNodeID = srcNodeID
		b.msgID = msgID
		b.fragCnt = fragCnt
		b.createdAt = now
		a.index[key] = idx
	}
	b := &a.slots[idx]
	bit := uint8(1) << fragIdx
	if b.gotMask&bit == 0 {
		if b.totalLen+len(slice) > udpRelayMaxReassembled {
			a.clearSlot(idx)
			return nil, nil
		}
		cp := b.parts[fragIdx]
		if cap(cp) < len(slice) {
			cp = make([]byte, len(slice))
		} else {
			cp = cp[:len(slice)]
		}
		copy(cp, slice)
		b.parts[fragIdx] = cp
		b.gotMask |= bit
		b.totalLen += len(cp)
	}
	wantMask := uint8((uint16(1) << fragCnt) - 1)
	if b.gotMask != wantMask {
		return nil, nil
	}
	var out []byte
	var poolBuf *[]byte
	if usePool && b.totalLen <= pooledPacketSize {
		poolBuf = rxPacketBufPool.Get().(*[]byte)
		out = (*poolBuf)[:b.totalLen]
	} else {
		out = make([]byte, b.totalLen)
	}
	off := 0
	for i := byte(0); i < fragCnt; i++ {
		off += copy(out[off:], b.parts[i])
	}
	a.clearSlot(idx)
	return out, poolBuf
}

type udpRelayRegionEndpoint struct {
	// Keep atomically accessed 64-bit fields first for 8-byte alignment on 32-bit targets.
	lastPongNs int64

	id              string
	name            string
	wsURL           string
	udpAddr         *net.UDPAddr
	token           [udpRelayTokenSize]byte
	hasToken        bool
	sticky          bool // retained live endpoint across round-robin / dual-stack DNS IP flips until new IP answers PONG
	lastProbeSentNs int64
	rttNs           int64

	// Adaptive SMUR single-packet MTU probing (falls back to udpRelayMaxInnerPayload = 1120B).
	pmtuCap           int32 // atomic; 0 or 1120 until probed up to udpRelayProbedInnerPayload (1200)
	pmtuV2            bool  // true once server returned an explicit tagged "PMTU" padded PONG
	pmtuProbesMissed  int
	pendingSmallRegs  int
	pendingPaddedRegs int
	lastPongServerTs  uint64
}

type relayRegionConfigReq struct {
	seq             uint64
	serverURL       string
	defaultPort     int
	defaultTokenB64 string
	regions         []proto.RelayRegion
}

func (m *MagicSock) resolveDualStackUDPRelayAddr(host string, port int) (*net.UDPAddr, error) {
	return m.resolveDualStackUDPRelayAddrCtx(context.Background(), host, port)
}

func (m *MagicSock) resolveDualStackUDPRelayAddrCtx(ctx context.Context, host string, port int) (*net.UDPAddr, error) {
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	hostPort := net.JoinHostPort(host, strconv.Itoa(port))
	useBypass := m.bypassTUN.Load()
	allowV6 := m.udp6Conn != nil || m.udpConnDualStack
	if allowV6 {
		rCtx, rCancel := context.WithTimeout(ctx, 2*time.Second)
		ua, err := bypass.ResolveUDPAddr(rCtx, "udp", hostPort, useBypass)
		rCancel()
		if err == nil && ua != nil {
			return canonicalizeUDPAddr(ua), nil
		}
		if err := ctx.Err(); err != nil {
			return nil, err
		}
	}
	rCtx, rCancel := context.WithTimeout(ctx, 2*time.Second)
	ua, err := bypass.ResolveUDPAddr(rCtx, "udp4", hostPort, useBypass)
	rCancel()
	if err != nil || ua == nil {
		return nil, err
	}
	return canonicalizeUDPAddr(ua), nil
}

// SetHomeRelayCallback registers an async listener notified whenever latency probing selects a new lowest-RTT HomeRelayID.
func (m *MagicSock) SetHomeRelayCallback(fn func(regionID string, rtt time.Duration)) {
	m.udpRelayMu.Lock()
	m.onHomeRelayChanged = fn
	m.udpRelayMu.Unlock()
}

// HomeRelayID returns the node's currently selected lowest-RTT relay region identifier.
func (m *MagicSock) HomeRelayID() string {
	m.udpRelayMu.RLock()
	defer m.udpRelayMu.RUnlock()
	return m.homeRelayID
}

// SetPeerHomeRelay records a peer's advertised HomeRelayID for peer-assisted SMUR relay routing.
func (m *MagicSock) SetPeerHomeRelay(peerID, regionID string) {
	peerID = strings.TrimSpace(peerID)
	if peerID == "" {
		return
	}
	regionID = strings.TrimSpace(regionID)
	m.udpRelayMu.Lock()
	if m.peerRelayHints == nil {
		m.peerRelayHints = make(map[string]string)
	}
	if regionID == "" {
		delete(m.peerRelayHints, peerID)
	} else {
		m.peerRelayHints[peerID] = regionID
	}
	m.udpRelayMu.Unlock()
}

// PreferredRelayRegion returns the preferred SMUR relay region ID for peerID,
// checking peerRelayHints before falling back to homeRelayID.
func (m *MagicSock) PreferredRelayRegion(peerID string) string {
	if m == nil {
		return ""
	}
	pid := strings.TrimSpace(peerID)
	m.udpRelayMu.RLock()
	defer m.udpRelayMu.RUnlock()
	if pid != "" {
		if hint := strings.TrimSpace(m.peerRelayHints[pid]); hint != "" {
			return hint
		}
	}
	return strings.TrimSpace(m.homeRelayID)
}

// ConfigureRelayRegionsAsync dispatches ConfigureRelayRegions off the /ws/signal read loop,
// coalescing rapid updates, cancelling superseded in-flight DNS lookups, and serializing
// state application onto a single worker goroutine.
func (m *MagicSock) ConfigureRelayRegionsAsync(serverURL string, defaultPort int, defaultTokenB64 string, regions []proto.RelayRegion) {
	if m == nil {
		return
	}
	select {
	case <-m.closedCh:
		return
	default:
	}
	cloned := append([]proto.RelayRegion(nil), regions...)
	m.regionCfgMu.Lock()
	select {
	case <-m.closedCh:
		m.regionCfgMu.Unlock()
		return
	default:
	}
	m.regionCfgSeq++
	m.regionCfgPending = &relayRegionConfigReq{
		seq:             m.regionCfgSeq,
		serverURL:       serverURL,
		defaultPort:     defaultPort,
		defaultTokenB64: defaultTokenB64,
		regions:         cloned,
	}
	if m.regionCfgCancel != nil {
		m.regionCfgCancel()
	}
	if !m.regionCfgRunning {
		m.regionCfgRunning = true
		go m.runRelayRegionConfigWorker()
	}
	m.regionCfgMu.Unlock()
}

func (m *MagicSock) runRelayRegionConfigWorker() {
	for {
		m.regionCfgMu.Lock()
		select {
		case <-m.closedCh:
			m.regionCfgPending = nil
			m.regionCfgCancel = nil
			m.regionCfgRunning = false
			m.regionCfgMu.Unlock()
			return
		default:
		}
		req := m.regionCfgPending
		if req == nil {
			m.regionCfgCancel = nil
			m.regionCfgRunning = false
			m.regionCfgMu.Unlock()
			return
		}
		m.regionCfgPending = nil
		ctx, cancel := context.WithCancel(context.Background())
		m.regionCfgCancel = cancel
		m.regionCfgMu.Unlock()

		m.configureRelayRegionsWithContext(ctx, req.seq, req.serverURL, req.defaultPort, req.defaultTokenB64, req.regions)
		cancel()
	}
}

// ConfigureRelayRegions configures multi-region SMUR UDP endpoints, resolves dual-stack IPv4/IPv6 addresses,
// and immediately probes all regions in parallel to lock onto the lowest-RTT HomeRelayID.
func (m *MagicSock) ConfigureRelayRegions(serverURL string, defaultPort int, defaultTokenB64 string, regions []proto.RelayRegion) {
	m.regionCfgMu.Lock()
	m.regionCfgSeq++
	seq := m.regionCfgSeq
	m.regionCfgPending = nil
	if m.regionCfgCancel != nil {
		m.regionCfgCancel()
	}
	m.regionCfgMu.Unlock()

	m.configureRelayRegionsWithContext(context.Background(), seq, serverURL, defaultPort, defaultTokenB64, regions)
}

func (m *MagicSock) configureRelayRegionsWithContext(ctx context.Context, seq uint64, serverURL string, defaultPort int, defaultTokenB64 string, regions []proto.RelayRegion) {
	u, _ := url.Parse(strings.TrimSpace(serverURL))
	defaultHost := ""
	if u != nil {
		defaultHost = u.Hostname()
	}

	var built []*udpRelayRegionEndpoint
	seenAddr := make(map[string]bool)
	candidates := 0
	appendRegion := func(id, name, host string, port int, wsURL, tokStr string) {
		if ctx.Err() != nil {
			return
		}
		if host == "" || port <= 0 || strings.TrimSpace(tokStr) == "" {
			return
		}
		rawTok, err := base64.RawURLEncoding.DecodeString(strings.TrimSpace(tokStr))
		if err != nil || len(rawTok) != udpRelayTokenSize {
			return
		}
		candidates++
		ua, err := m.resolveDualStackUDPRelayAddrCtx(ctx, host, port)
		if err != nil || ua == nil {
			return
		}
		key := id + "|" + ua.String()
		if seenAddr[key] {
			return
		}
		seenAddr[key] = true
		ep := &udpRelayRegionEndpoint{
			id:       id,
			name:     name,
			wsURL:    strings.TrimSpace(wsURL),
			udpAddr:  ua,
			hasToken: true,
			pmtuCap:  udpRelayMaxInnerPayload,
		}
		copy(ep.token[:], rawTok)
		built = append(built, ep)
	}

	for _, r := range regions {
		if ctx.Err() != nil {
			return
		}
		host := strings.TrimSpace(r.Host)
		if host == "" && r.WSSURL != "" {
			if ru, err := url.Parse(r.WSSURL); err == nil && ru.Hostname() != "" {
				host = ru.Hostname()
			}
		}
		if host == "" {
			host = defaultHost
		}
		port := r.UDPRelayPort
		if port <= 0 {
			port = defaultPort
		}
		rid := strings.TrimSpace(r.ID)
		if rid == "" {
			rid = "default"
		}
		appendRegion(rid, r.Name, host, port, r.WSSURL, defaultTokenB64)
	}

	if len(built) == 0 && ctx.Err() == nil && defaultHost != "" && defaultPort > 0 && strings.TrimSpace(defaultTokenB64) != "" {
		appendRegion("default", "Default", defaultHost, defaultPort, "", defaultTokenB64)
	}
	if ctx.Err() != nil {
		return
	}

	nowNs := time.Now().UnixNano()
	cutoff := nowNs - int64(udpRelayFreshWindow)

	// Serialize state application using fixed lock order: regionCfgMu -> udpRelayMu.
	m.regionCfgMu.Lock()
	select {
	case <-m.closedCh:
		m.regionCfgMu.Unlock()
		return
	default:
	}
	if m.regionCfgSeq != seq {
		m.regionCfgMu.Unlock()
		return
	}

	m.udpRelayMu.Lock()
	if len(built) == 0 {
		// Preserve a recently-alive UDP relay if DNS failed transiently for configured regions;
		// only clear unconditionally when no valid candidates were configured or nothing is fresh.
		if candidates == 0 || !m.hasFreshUDPRelayLocked(cutoff) {
			m.clearUDPRelayLocked()
		}
		m.udpRelayMu.Unlock()
		m.regionCfgMu.Unlock()
		return
	}

	// Copy liveness, RTT, and verified PMTU state for unchanged endpoints.
	builtByID := make(map[string]*udpRelayRegionEndpoint, len(built))
	for _, next := range built {
		if _, exists := builtByID[next.id]; !exists {
			builtByID[next.id] = next
		}
		for _, prev := range m.udpRelayRegions {
			if prev.id == next.id && udpAddrEqual(prev.udpAddr, next.udpAddr) {
				copyUDPRelayEndpointState(next, prev)
				break
			}
		}
	}

	// Retain at most one recently-alive previous IP per region ID across round-robin or dual-stack
	// DNS IP flips so we keep sending on the proven endpoint (no spurious WSS fallback) while
	// probing the new IP in parallel; handleUDPRelayPacket prunes sticky duplicates on PONG.
	stickyByID := make(map[string]*udpRelayRegionEndpoint)
	for _, prev := range m.udpRelayRegions {
		if prev.udpAddr == nil || !prev.hasToken {
			continue
		}
		prevPong := atomic.LoadInt64(&prev.lastPongNs)
		if prevPong < cutoff {
			continue
		}
		replacement, stillConfigured := builtByID[prev.id]
		if !stillConfigured {
			continue
		}
		key := prev.id + "|" + prev.udpAddr.String()
		if seenAddr[key] {
			continue
		}
		curSticky := stickyByID[prev.id]
		if curSticky == nil || (!prev.sticky && curSticky.sticky) || prevPong > atomic.LoadInt64(&curSticky.lastPongNs) {
			stickyCopy := &udpRelayRegionEndpoint{
				id:       prev.id,
				name:     replacement.name,
				wsURL:    replacement.wsURL,
				udpAddr:  prev.udpAddr,
				token:    replacement.token, // apply any rotated HMAC token
				hasToken: replacement.hasToken,
				sticky:   true,
			}
			copyUDPRelayEndpointState(stickyCopy, prev)
			stickyByID[prev.id] = stickyCopy
		}
	}
	for _, st := range stickyByID {
		built = append(built, st)
	}

	prevLastPong := m.lastUDPRelayPongNs.Load()
	m.udpRelayRegions = built
	best := pickBestUDPRelayRegionLocked(m.udpRelayRegions, m.homeRelayID, nowNs)
	if best == nil {
		best = built[0]
	}
	addrChanged := m.udpRelayAddr == nil || !udpAddrEqual(m.udpRelayAddr, best.udpAddr)
	m.udpRelayAddr = best.udpAddr
	m.udpRelayToken = best.token
	m.udpRelayHasToken = best.hasToken
	if m.homeRelayID == "" && best.id != "" {
		m.homeRelayID = best.id
	}
	bestLastPong := atomic.LoadInt64(&best.lastPongNs)
	if bestLastPong > 0 {
		m.lastUDPRelayPongNs.Store(bestLastPong)
	} else if addrChanged && prevLastPong < cutoff {
		m.lastUDPRelayPongNs.Store(0)
	}
	m.udpRelayMu.Unlock()
	m.regionCfgMu.Unlock()

	m.sendUDPRelayRegister()
}

func copyUDPRelayEndpointState(dst, src *udpRelayRegionEndpoint) {
	atomic.StoreInt64(&dst.lastPongNs, atomic.LoadInt64(&src.lastPongNs))
	dst.rttNs = src.rttNs
	dst.lastProbeSentNs = src.lastProbeSentNs
	pmtu := atomic.LoadInt32(&src.pmtuCap)
	if pmtu < udpRelayMaxInnerPayload || pmtu > udpRelayMaxSinglePacketPayload {
		pmtu = udpRelayMaxInnerPayload
	}
	atomic.StoreInt32(&dst.pmtuCap, pmtu)
	dst.pmtuV2 = src.pmtuV2
	dst.pmtuProbesMissed = src.pmtuProbesMissed
	dst.pendingSmallRegs = src.pendingSmallRegs
	dst.pendingPaddedRegs = src.pendingPaddedRegs
	dst.lastPongServerTs = src.lastPongServerTs
}

func (m *MagicSock) hasFreshUDPRelayLocked(cutoff int64) bool {
	for _, r := range m.udpRelayRegions {
		if r.hasToken && r.udpAddr != nil && atomic.LoadInt64(&r.lastPongNs) >= cutoff {
			return true
		}
	}
	return m.udpRelayAddr != nil && m.udpRelayHasToken && m.lastUDPRelayPongNs.Load() >= cutoff
}

func pickBestUDPRelayRegionLocked(regions []*udpRelayRegionEndpoint, currentID string, nowNs int64) *udpRelayRegionEndpoint {
	var best *udpRelayRegionEndpoint
	var cur *udpRelayRegionEndpoint
	cutoff := nowNs - int64(udpRelayFreshWindow)
	for _, r := range regions {
		if atomic.LoadInt64(&r.lastPongNs) < cutoff {
			continue
		}
		if r.id == currentID && (cur == nil || (cur.sticky && !r.sticky)) {
			cur = r
		}
		if best == nil ||
			(best.sticky && !r.sticky && best.id == r.id) ||
			(r.rttNs > 0 && (best.rttNs <= 0 || r.rttNs < best.rttNs)) {
			best = r
		}
	}
	if best == nil {
		return nil
	}
	if cur != nil && cur != best && !cur.sticky && cur.rttNs > 0 && best.rttNs > 0 {
		if best.rttNs*100 >= cur.rttNs*85 {
			return cur
		}
	}
	return best
}

func (m *MagicSock) selectUDPRelayTarget(destNodeID string) (*net.UDPAddr, [udpRelayTokenSize]byte, bool) {
	addr, tok, _, _, ok := m.selectUDPRelayTargetWithMTU(destNodeID)
	return addr, tok, ok
}

func endpointInnerPayloadCap(r *udpRelayRegionEndpoint) int {
	if r == nil {
		return udpRelayMaxInnerPayload
	}
	c := int(atomic.LoadInt32(&r.pmtuCap))
	if c < udpRelayMaxInnerPayload || c > udpRelayMaxSinglePacketPayload {
		return udpRelayMaxInnerPayload
	}
	return c
}

func (m *MagicSock) selectUDPRelayTargetWithMTU(destNodeID string) (*net.UDPAddr, [udpRelayTokenSize]byte, *udpRelayRegionEndpoint, int, bool) {
	nowNs := time.Now().UnixNano()
	cutoff := nowNs - int64(udpRelayFreshWindow)

	m.udpRelayMu.RLock()
	defer m.udpRelayMu.RUnlock()

	if peerRegion := m.peerRelayHints[destNodeID]; peerRegion != "" {
		for _, r := range m.udpRelayRegions {
			if r.id == peerRegion && r.hasToken && r.udpAddr != nil && atomic.LoadInt64(&r.lastPongNs) >= cutoff {
				return r.udpAddr, r.token, r, endpointInnerPayloadCap(r), true
			}
		}
	}
	for _, r := range m.udpRelayRegions {
		if r.id == m.homeRelayID && r.hasToken && r.udpAddr != nil && atomic.LoadInt64(&r.lastPongNs) >= cutoff {
			return r.udpAddr, r.token, r, endpointInnerPayloadCap(r), true
		}
	}
	for _, r := range m.udpRelayRegions {
		if r.hasToken && r.udpAddr != nil && atomic.LoadInt64(&r.lastPongNs) >= cutoff {
			return r.udpAddr, r.token, r, endpointInnerPayloadCap(r), true
		}
	}
	last := m.lastUDPRelayPongNs.Load()
	if m.udpRelayAddr != nil && m.udpRelayHasToken && last >= cutoff {
		return m.udpRelayAddr, m.udpRelayToken, nil, udpRelayMaxInnerPayload, true
	}
	return nil, [udpRelayTokenSize]byte{}, nil, udpRelayMaxInnerPayload, false
}
