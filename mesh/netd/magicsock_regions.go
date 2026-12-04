package netd

import (
	"context"
	"encoding/base64"
	"net"
	"net/url"
	"strconv"
	"strings"
	"time"

	"sshmon/mesh/proto"
)

type clientFragBucket struct {
	srcNodeID string
	msgID     uint16
	fragCnt   byte
	gotMask   uint8
	totalLen  int
	createdAt time.Time
	parts     [udpRelayMaxFrags][]byte
}

type clientFragReassembler struct {
	slots [64]clientFragBucket
	next  int
}

func (a *clientFragReassembler) push(srcNodeID string, msgID uint16, fragIdx, fragCnt byte, slice []byte, now time.Time) []byte {
	if fragCnt <= 1 || fragCnt > udpRelayMaxFrags || fragIdx >= fragCnt || len(slice) == 0 || len(slice) > udpRelayMaxInnerPayload {
		return nil
	}
	const ttl = 3 * time.Second
	idx := -1
	for i := range a.slots {
		b := &a.slots[i]
		if b.fragCnt != 0 && b.msgID == msgID && b.srcNodeID == srcNodeID && now.Sub(b.createdAt) <= ttl {
			if b.fragCnt != fragCnt {
				return nil
			}
			idx = i
			break
		}
	}
	if idx < 0 {
		idx = a.next
		a.next = (a.next + 1) % len(a.slots)
		a.slots[idx] = clientFragBucket{
			srcNodeID: srcNodeID,
			msgID:     msgID,
			fragCnt:   fragCnt,
			createdAt: now,
		}
	}
	b := &a.slots[idx]
	bit := uint8(1) << fragIdx
	if b.gotMask&bit == 0 {
		if b.totalLen+len(slice) > udpRelayMaxReassembled {
			*b = clientFragBucket{}
			return nil
		}
		cp := make([]byte, len(slice))
		copy(cp, slice)
		b.parts[fragIdx] = cp
		b.gotMask |= bit
		b.totalLen += len(cp)
	}
	wantMask := (uint8(1) << fragCnt) - 1
	if b.gotMask != wantMask {
		return nil
	}
	out := make([]byte, 0, b.totalLen)
	for i := byte(0); i < fragCnt; i++ {
		out = append(out, b.parts[i]...)
	}
	*b = clientFragBucket{}
	return out
}

type udpRelayRegionEndpoint struct {
	id              string
	name            string
	wsURL           string
	udpAddr         *net.UDPAddr
	token           [udpRelayTokenSize]byte
	hasToken        bool
	lastProbeSentNs int64
	lastPongNs      int64
	rttNs           int64
}

func (m *MagicSock) resolveDualStackUDPRelayAddr(host string, port int) (*net.UDPAddr, error) {
	hostPort := net.JoinHostPort(host, strconv.Itoa(port))
	bypass := m.bypassTUN.Load()
	allowV6 := m.udp6Conn != nil || m.udpConnDualStack
	if allowV6 {
		rCtx, rCancel := context.WithTimeout(context.Background(), 2*time.Second)
		ua, err := resolveUDPAddrBypassTUN(rCtx, "udp", hostPort, bypass)
		rCancel()
		if err == nil && ua != nil {
			return canonicalizeUDPAddr(ua), nil
		}
	}
	rCtx, rCancel := context.WithTimeout(context.Background(), 2*time.Second)
	ua, err := resolveUDPAddrBypassTUN(rCtx, "udp4", hostPort, bypass)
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

// ConfigureRelayRegions configures multi-region SMUR UDP endpoints, resolves dual-stack IPv4/IPv6 addresses,
// and immediately probes all regions in parallel to lock onto the lowest-RTT HomeRelayID.
func (m *MagicSock) ConfigureRelayRegions(serverURL string, defaultPort int, defaultTokenB64 string, regions []proto.RelayRegion) {
	u, _ := url.Parse(strings.TrimSpace(serverURL))
	defaultHost := ""
	if u != nil {
		defaultHost = u.Hostname()
	}

	var built []*udpRelayRegionEndpoint
	seenAddr := make(map[string]bool)
	appendRegion := func(id, name, host string, port int, wsURL, tokStr string) {
		if host == "" || port <= 0 || strings.TrimSpace(tokStr) == "" {
			return
		}
		rawTok, err := base64.RawURLEncoding.DecodeString(strings.TrimSpace(tokStr))
		if err != nil || len(rawTok) != udpRelayTokenSize {
			return
		}
		ua, err := m.resolveDualStackUDPRelayAddr(host, port)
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
		}
		copy(ep.token[:], rawTok)
		built = append(built, ep)
	}

	for _, r := range regions {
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

	if len(built) == 0 && defaultHost != "" && defaultPort > 0 && strings.TrimSpace(defaultTokenB64) != "" {
		appendRegion("default", "Default", defaultHost, defaultPort, "", defaultTokenB64)
	}
	if len(built) == 0 {
		m.clearUDPRelay()
		return
	}

	nowNs := time.Now().UnixNano()
	m.udpRelayMu.Lock()
	for _, next := range built {
		for _, prev := range m.udpRelayRegions {
			if prev.id == next.id && udpAddrEqual(prev.udpAddr, next.udpAddr) {
				next.lastPongNs = prev.lastPongNs
				next.rttNs = prev.rttNs
				break
			}
		}
	}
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
	if best.lastPongNs > 0 {
		m.lastUDPRelayPongNs.Store(best.lastPongNs)
	} else if addrChanged {
		m.lastUDPRelayPongNs.Store(0)
	}
	m.udpRelayMu.Unlock()

	m.sendUDPRelayRegister()
}

func pickBestUDPRelayRegionLocked(regions []*udpRelayRegionEndpoint, currentID string, nowNs int64) *udpRelayRegionEndpoint {
	var best *udpRelayRegionEndpoint
	var cur *udpRelayRegionEndpoint
	cutoff := nowNs - int64(udpRelayFreshWindow)
	for _, r := range regions {
		if r.lastPongNs < cutoff {
			continue
		}
		if r.id == currentID {
			cur = r
		}
		if best == nil || (r.rttNs > 0 && (best.rttNs <= 0 || r.rttNs < best.rttNs)) {
			best = r
		}
	}
	if best == nil {
		return nil
	}
	if cur != nil && cur != best && cur.rttNs > 0 && best.rttNs > 0 {
		if best.rttNs*100 >= cur.rttNs*85 {
			return cur
		}
	}
	return best
}

func (m *MagicSock) selectUDPRelayTarget(destNodeID string) (*net.UDPAddr, [udpRelayTokenSize]byte, bool) {
	nowNs := time.Now().UnixNano()
	cutoff := nowNs - int64(udpRelayFreshWindow)

	m.udpRelayMu.RLock()
	defer m.udpRelayMu.RUnlock()

	if peerRegion := m.peerRelayHints[destNodeID]; peerRegion != "" {
		for _, r := range m.udpRelayRegions {
			if r.id == peerRegion && r.hasToken && r.udpAddr != nil && r.lastPongNs >= cutoff {
				return r.udpAddr, r.token, true
			}
		}
	}
	for _, r := range m.udpRelayRegions {
		if r.id == m.homeRelayID && r.hasToken && r.udpAddr != nil && r.lastPongNs >= cutoff {
			return r.udpAddr, r.token, true
		}
	}
	for _, r := range m.udpRelayRegions {
		if r.hasToken && r.udpAddr != nil && r.lastPongNs >= cutoff {
			return r.udpAddr, r.token, true
		}
	}
	last := m.lastUDPRelayPongNs.Load()
	if m.udpRelayAddr != nil && m.udpRelayHasToken && last >= cutoff {
		return m.udpRelayAddr, m.udpRelayToken, true
	}
	return nil, [udpRelayTokenSize]byte{}, false
}
