package netd

import (
	"cmp"
	"context"
	"errors"
	"maps"
	"net"
	"net/netip"
	"runtime"
	"strings"
	"time"

	"sshmon/mesh/conn"
	"sshmon/mesh/proto"
	"sshmon/mesh/sshcore"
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
	snap := d.snapshotPeerRoute(pid)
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

// ConnPreferences returns global BypassTUN (from netPrefs, single source of truth)
// combined with persisted per-host BypassOverride values.
func (d *Daemon) ConnPreferences() conn.Preferences {
	out := conn.Preferences{PerHost: make(map[string]proto.BypassOverride), BypassTUNSupported: runtime.GOOS != "ios"}
	if d == nil {
		return out
	}
	d.stateMu.RLock()
	out.BypassTUN = d.netPrefs.BypassTUN
	maps.Copy(out.PerHost, d.perHostBypass)
	d.stateMu.RUnlock()
	return out
}

func (d *Daemon) setGlobalBypassTUN(ctx context.Context, nextNet proto.NetPreferences, hasSession bool, stateDir string) error {
	if hasSession {
		_, err := d.UpdateNetPreferences(ctx, nextNet)
		return err
	}
	if strings.TrimSpace(stateDir) != "" {
		if err := saveNetPreferences(stateDir, nextNet); err != nil {
			return err
		}
	}
	d.stateMu.Lock()
	d.netPrefs.BypassTUN = nextNet.BypassTUN
	d.stateMu.Unlock()
	return nil
}

// UpdateConnPreferences persists global BypassTUN (via netPrefs) and per-host bypass overrides.
// BypassTUNSupported is response-only and ignored on input.
func (d *Daemon) UpdateConnPreferences(ctx context.Context, prefs conn.Preferences) (conn.Preferences, error) {
	if d == nil {
		return d.ConnPreferences(), errors.New("daemon unavailable")
	}
	perHost, err := normalizePerHostBypass(prefs.PerHost, true)
	if err != nil {
		return d.ConnPreferences(), err
	}
	d.stateMu.RLock()
	nextNet, hasSession, stateDir := d.netPrefs, d.session != nil, d.cfg.StateDir
	d.stateMu.RUnlock()
	if nextNet.BypassTUN != prefs.BypassTUN {
		nextNet.BypassTUN = prefs.BypassTUN
		if err := d.setGlobalBypassTUN(cmp.Or(ctx, d.ctx, context.Background()), nextNet, hasSession, stateDir); err != nil {
			return d.ConnPreferences(), err
		}
	}
	if err := savePerHostBypass(stateDir, perHost); err != nil {
		return d.ConnPreferences(), err
	}
	d.stateMu.Lock()
	d.perHostBypass = perHost
	d.stateMu.Unlock()
	return d.ConnPreferences(), nil
}

func (d *Daemon) notifySSHLifecycle(ev conn.EnvEvent) {
	if mgr := d.existingNativeSSH(); mgr != nil && mgr.lifecycle != nil {
		mgr.lifecycle.NotifyEnvironment(ev)
	}
}

func platformCaps() conn.PlatformCaps {
	desktop := runtime.GOOS != "ios"
	return conn.PlatformCaps{
		OpenSSH:   desktop,
		BypassTUN: desktop,
	}
}

func connectionRequestToTarget(req sshcore.ConnectionRequest) conn.Target {
	var jumpChain []sshcore.JumpConfig
	if len(req.JumpChain) > 0 {
		jumpChain = append([]sshcore.JumpConfig(nil), req.JumpChain...)
	} else if req.Jump != nil {
		jumpChain = []sshcore.JumpConfig{*req.Jump}
	}
	peerID := strings.TrimSpace(req.PeerNodeID)
	var peerSvc proto.PeerService
	if sshcore.IsHostSSHRoute(req.PeerRoute) {
		peerSvc = proto.PeerServiceHostSSH
	} else if peerID != "" {
		peerSvc = proto.PeerServiceSubnet
	}
	return conn.Target{
		ServerID:              req.ServerID,
		Host:                  req.Host,
		Port:                  req.Port,
		Username:              req.Username,
		AuthMethod:            req.AuthMethod,
		Password:              req.Password,
		PrivateKeyPath:        req.PrivateKeyPath,
		IdentityFiles:         append([]string(nil), req.IdentityFiles...),
		PrivateKeyPEM:         req.PrivateKeyPEM,
		Passphrase:            req.Passphrase,
		CertificatePath:       req.CertificatePath,
		CertificatePEM:        req.CertificatePEM,
		IdentityAgent:         req.IdentityAgent,
		ExternalKeys:          append([]sshcore.ExternalKeySpec(nil), req.ExternalKeys...),
		TimeoutSeconds:        req.TimeoutSeconds,
		BypassOverride:        proto.BypassInherit, // Single source of truth: ignore req.BypassTUN.
		PeerNodeID:            peerID,
		PeerService:           peerSvc,
		JumpChain:             jumpChain,
		PreferredLocale:       req.PreferredLocale,
		PersistentSessionMode: req.PersistentSessionMode,
		PersistentSessionName: req.PersistentSessionName,
	}
}

// planSSHConnection plans req via conn.RoutePlanner using netPrefs.BypassTUN and
// conn_prefs.json per-host overrides as the sole BypassTUN source (client req.BypassTUN is ignored).
func (d *Daemon) planSSHConnection(ctx context.Context, req sshcore.ConnectionRequest, kind conn.StreamKind) (conn.RoutePlan, sshcore.ConnectionRequest, error) {
	mgr := d.NativeSSH()
	if mgr == nil || mgr.planner == nil {
		return conn.RoutePlan{}, sshcore.ConnectionRequest{}, errors.New("SSH route planner unavailable")
	}
	target := connectionRequestToTarget(req)
	plan, err := mgr.planner.PlanFor(ctx, target, kind)
	if err != nil {
		return plan, sshcore.ConnectionRequest{}, err
	}
	if len(plan.Candidates) == 0 {
		return plan, sshcore.ConnectionRequest{}, conn.ErrRouteUnavailable
	}
	step := plan.Candidates[0]
	if kind == conn.StreamKindMonitor && step.Engine == proto.EngineNetd {
		// Legacy /v1/ssh/bridge/monitor (removed in P1-03) still opens an SSH session over sshcore.
		// Resolve the matching sshcore step so pool key and BypassTUN match PTY/exec/SFTP.
		step.Engine = proto.EngineSSHCore
		step.PeerService = target.PeerService
		step.BypassTUN = conn.ResolveBypassTUN(platformCaps(), d.ConnPreferences(), plan.Target.ServerID, proto.BypassInherit)
	}
	planned := plan.Target.ToConnectionRequest(step)
	planned.PoolLane = strings.TrimSpace(req.PoolLane)
	planned.KnownHostsPath = strings.TrimSpace(req.KnownHostsPath)
	return plan, planned, nil
}
