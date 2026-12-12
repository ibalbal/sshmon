package netd

import (
	"cmp"
	"context"
	"net"
	"net/netip"
	"reflect"
	"runtime"
	"strings"
	"time"

	"sshmon/mesh/conn"
	"sshmon/mesh/proto"
)

type peerRouteSnapshot struct {
	found, directOnly, hasActiveConn, hasVerifiedUDP, hasRelay bool
	peer                                                       proto.NodeInfo
	endpoints                                                  []proto.CandidateEndpoint
	metaRemoteAddr, activeRemoteAddr, relayVia                 string
	metaLink, activeLink                                       proto.LinkType
	metaRTT                                                    int64
	metaRTTUpdatedAt, verifiedPongAt                           time.Time
	activePathTier                                             int
	activeRemoteUDP, verifiedAddr                              *net.UDPAddr
	verifiedRTT                                                time.Duration
}

func isPeerConnLive(e *peerConnEntry) bool {
	return e != nil && !e.draining.Load() && (e.conn == nil || e.conn.Context().Err() == nil)
}

func (d *Daemon) snapshotPeerRoute(peerID string) peerRouteSnapshot {
	var snap peerRouteSnapshot
	d.connMu.Lock()
	if e := d.activeConns[peerID]; isPeerConnLive(e) {
		snap.hasActiveConn, snap.activeLink = true, e.linkType
		snap.activePathTier, snap.activeRemoteUDP, snap.activeRemoteAddr = e.pathTier, e.remoteUDP, e.remoteAddr
	}
	d.connMu.Unlock()

	var daemonHomeRelay string
	d.stateMu.RLock()
	if peer, ok := d.peers[peerID]; ok {
		snap.found, snap.peer = true, peer
		snap.endpoints = append([]proto.CandidateEndpoint(nil), peer.Endpoints...)
	}
	snap.directOnly, daemonHomeRelay = d.netPrefs.DirectOnly, d.homeRelayID
	if meta := d.peerMeta[peerID]; meta != nil {
		snap.metaLink, snap.metaRemoteAddr = meta.linkType, meta.remoteAddr
		snap.metaRTT, snap.metaRTTUpdatedAt = meta.rttMillis, meta.rttUpdatedAt
	}
	d.stateMu.RUnlock()

	if d.magicsock != nil {
		snap.verifiedAddr, snap.verifiedRTT, snap.verifiedPongAt, _, snap.hasVerifiedUDP =
			d.magicsock.VerifiedUDPPath(peerID, directPathFreshDuration)
		snap.hasRelay = d.magicsock.HasRelay()
		snap.relayVia = d.magicsock.PreferredRelayRegion(peerID)
	}
	snap.relayVia = cmp.Or(snap.relayVia, strings.TrimSpace(snap.peer.HomeRelayID), strings.TrimSpace(daemonHomeRelay))
	return snap
}

// PeerRouteState summarizes current Mesh reachability and host capabilities for conn.RoutePlanner.
func (d *Daemon) PeerRouteState(peerID string) (conn.PeerRouteState, bool) {
	pid := strings.TrimSpace(peerID)
	if d == nil || pid == "" {
		return conn.PeerRouteState{}, false
	}
	snap := d.snapshotPeerRoute(pid)
	if !snap.found {
		return conn.PeerRouteState{}, false
	}
	var hasLAN, hasNonLAN bool
	for _, ep := range snap.endpoints {
		if strings.TrimSpace(ep.Addr) == "" {
			continue
		}
		if strings.EqualFold(strings.TrimSpace(ep.Kind), "lan") {
			hasLAN = true
		} else {
			hasNonLAN = true
		}
	}
	activeDirect := snap.hasActiveConn && snap.activeLink == proto.LinkDirect
	activeLAN := activeDirect && (snap.activePathTier == 0 || matchesLANEndpoint(snap.endpoints, snap.activeRemoteUDP, snap.activeRemoteAddr))
	verifiedLAN := snap.hasVerifiedUDP && (matchesLANEndpoint(snap.endpoints, snap.verifiedAddr, "") ||
		(activeLAN && udpAddrEqual(snap.verifiedAddr, snap.activeRemoteUDP)))

	return conn.PeerRouteState{
		Online:              snap.peer.Online,
		LAN:                 activeLAN || verifiedLAN || (!snap.hasActiveConn && hasLAN),
		Direct:              (activeDirect && !activeLAN) || (snap.hasVerifiedUDP && !verifiedLAN) || hasNonLAN,
		Relay:               !snap.directOnly && snap.hasRelay,
		RelayVia:            snap.relayVia,
		SupportsPeerMetrics: snap.peer.AllowHostMetrics,
		SupportsPeerPTY:     snap.peer.AllowHostPTY,
		SupportsHostSSH:     snap.peer.AllowHostSSH,
	}, true
}

// PeerRouteInfo builds a validated observed RouteInfo for a Mesh peer link,
// or nil when the peer is currently disconnected.
func (d *Daemon) PeerRouteInfo(peerID string, fallbackLink proto.LinkType) *proto.RouteInfo {
	pid := strings.TrimSpace(peerID)
	if pid == "" {
		return nil
	}
	if d == nil {
		return minimalPeerRouteInfo(pid, fallbackLink)
	}
	return d.peerRouteInfo(pid, fallbackLink, d.snapshotPeerRoute(pid))
}

func (d *Daemon) peerRouteInfo(pid string, fallbackLink proto.LinkType, snap peerRouteSnapshot) *proto.RouteInfo {
	link := fallbackLink
	if snap.hasActiveConn && snap.activeLink != "" && snap.activeLink != proto.LinkDisconnected {
		link = snap.activeLink
	} else if snap.metaLink != "" && snap.metaLink != proto.LinkDisconnected {
		link = snap.metaLink
	}
	if link == "" || link == proto.LinkDisconnected {
		return nil
	}
	info := &proto.RouteInfo{
		Engine: proto.EngineNetd, Via: []string{pid}, RTTms: -1,
		PeerService: proto.PeerServicePeer, ObservedAt: time.Now().UTC(),
	}
	var ifDst *net.UDPAddr
	if link == proto.LinkRelay {
		info.Kind = proto.RouteMeshRelay
		if snap.relayVia != "" {
			info.Via = []string{snap.relayVia, pid}
		}
		if snap.metaRTT > 0 {
			info.RTTms = int(snap.metaRTT)
		}
	} else {
		var isLAN bool
		var remoteStr string
		if snap.hasActiveConn && snap.activeLink == proto.LinkDirect {
			ifDst, remoteStr = snap.activeRemoteUDP, snap.activeRemoteAddr
			isLAN = snap.activePathTier == 0 || matchesLANEndpoint(snap.endpoints, ifDst, remoteStr)
		} else {
			remoteStr = snap.metaRemoteAddr
			if ap, ok := parseCanonicalAddrPort(remoteStr); ok {
				ifDst = net.UDPAddrFromAddrPort(ap)
			} else if snap.hasVerifiedUDP {
				ifDst = snap.verifiedAddr
			}
			isLAN = (remoteStr != "" && matchesLANEndpoint(snap.endpoints, ifDst, remoteStr)) ||
				(snap.hasVerifiedUDP && (remoteStr == "" || sameEndpointAddr(snap.verifiedAddr, remoteStr)) &&
					matchesLANEndpoint(snap.endpoints, snap.verifiedAddr, ""))
		}
		info.Kind = proto.RouteMeshDirect
		if isLAN {
			info.Kind = proto.RouteLAN
		}
		if rttMs := selectDirectRTTMillis(snap, ifDst, remoteStr); rttMs > 0 {
			info.RTTms = int(rttMs)
		}
	}
	if d.magicsock != nil {
		if ifName := d.magicsock.BoundInterfaceName(ifDst); ifName != "" {
			info.BypassTUN, info.Interface = true, ifName
		}
	}
	return info
}

// localForwardRoute gives the status endpoint a stable observation timestamp.
// Repeated reads of an unchanged route must return the same status.
func (d *Daemon) localForwardRoute(peerID string, fallbackLink proto.LinkType, createdAt time.Time) *proto.RouteInfo {
	snap := d.snapshotPeerRoute(peerID)
	route := d.peerRouteInfo(peerID, fallbackLink, snap)
	if route == nil {
		return nil
	}
	at := createdAt
	if snap.metaRTTUpdatedAt.After(at) {
		at = snap.metaRTTUpdatedAt
	}
	if snap.verifiedPongAt.After(at) {
		at = snap.verifiedPongAt
	}
	route.ObservedAt = at.UTC()
	return route
}

func selectDirectRTTMillis(snap peerRouteSnapshot, remoteUDP *net.UDPAddr, remoteStr string) int64 {
	rttMs := snap.metaRTT
	if !snap.hasVerifiedUDP || snap.verifiedRTT <= 0 {
		return rttMs
	}
	matches := true
	if snap.verifiedAddr != nil {
		if remoteUDP != nil {
			matches = udpAddrEqual(snap.verifiedAddr, remoteUDP)
		} else if remoteStr != "" {
			matches = sameEndpointAddr(snap.verifiedAddr, remoteStr)
		}
	}
	if matches && (rttMs <= 0 || (!snap.verifiedPongAt.IsZero() && snap.verifiedPongAt.After(snap.metaRTTUpdatedAt))) {
		return max(int64(1), snap.verifiedRTT.Milliseconds())
	}
	return rttMs
}

func minimalPeerRouteInfo(peerID string, link proto.LinkType) *proto.RouteInfo {
	pid := strings.TrimSpace(peerID)
	if pid == "" || link == "" || link == proto.LinkDisconnected {
		return nil
	}
	kind := proto.RouteMeshDirect
	if link == proto.LinkRelay {
		kind = proto.RouteMeshRelay
	}
	return &proto.RouteInfo{Kind: kind, Engine: proto.EngineNetd, Via: []string{pid}, RTTms: -1, PeerService: proto.PeerServicePeer, ObservedAt: time.Now().UTC()}
}
func matchesLANEndpoint(endpoints []proto.CandidateEndpoint, udp *net.UDPAddr, addrStr string) bool {
	targetUDP, hasUDP := udpAddrToCanonicalAddrPort(udp)
	targetStr, hasStr := parseCanonicalAddrPort(addrStr)
	for _, ep := range endpoints {
		if (hasUDP || hasStr) && strings.EqualFold(strings.TrimSpace(ep.Kind), "lan") {
			if epAP, ok := parseCanonicalAddrPort(ep.Addr); ok && ((hasUDP && epAP == targetUDP) || (hasStr && epAP == targetStr)) {
				return true
			}
		}
	}
	return false
}

func sameEndpointAddr(udp *net.UDPAddr, addrStr string) bool {
	a, okA := udpAddrToCanonicalAddrPort(udp)
	b, okB := parseCanonicalAddrPort(addrStr)
	return okA && okB && a == b
}
func parseCanonicalAddrPort(raw string) (netip.AddrPort, bool) {
	if ap, err := netip.ParseAddrPort(strings.TrimSpace(raw)); err == nil {
		return netip.AddrPortFrom(ap.Addr().Unmap(), ap.Port()), true
	}
	return netip.AddrPort{}, false
}
func udpAddrToCanonicalAddrPort(u *net.UDPAddr) (netip.AddrPort, bool) {
	if u != nil && len(u.IP) > 0 && u.Port > 0 && u.Port <= 65535 {
		if ip, ok := netip.AddrFromSlice(u.IP); ok {
			return netip.AddrPortFrom(ip.Unmap(), uint16(u.Port)), true
		}
	}
	return netip.AddrPort{}, false
}

// UpdateNetPreferences persists the Mesh settings before publishing them. netPrefsUpdateMu
// serializes Mesh preference writers, so the file write happens outside stateMu.
func (d *Daemon) UpdateNetPreferences(_ context.Context, prefs proto.NetPreferences) (proto.DaemonStatus, error) {
	d.netPrefsUpdateMu.Lock()
	defer d.netPrefsUpdateMu.Unlock()
	if err := saveNetPreferences(d.cfg.StateDir, prefs); err != nil {
		return d.BuildStatus(), err
	}
	d.stateMu.Lock()
	changed := !reflect.DeepEqual(d.netPrefs, prefs)
	d.netPrefs = prefs
	serverURL := d.session.ServerURL
	d.stateMu.Unlock()

	if d.portMapper != nil {
		d.portMapper.SetEnabled(prefs.EnablePortMap)
		if prefs.EnablePortMap && !isLoopbackServerURL(serverURL) {
			go func() {
				pCtx, cancel := context.WithTimeout(d.ctx, 2*time.Second)
				_, _ = d.portMapper.ProbeAndMap(pCtx)
				cancel()
				d.refreshNATProbeAndBroadcast(d.ctx)
			}()
		} else {
			go d.refreshNATProbeAndBroadcast(d.ctx)
		}
	}
	if changed {
		d.publishDaemonStatusChange()
	}
	return d.BuildStatus(), nil
}

func platformCaps() conn.PlatformCaps {
	desktop := runtime.GOOS != "ios"
	return conn.PlatformCaps{
		OpenSSH:   desktop,
		BypassTUN: desktop,
	}
}
