package netd

import (
	"cmp"
	"context"
	"fmt"
	"log"
	"net"
	"runtime"
	"strings"
	"time"

	"sshmon/mesh/conn"
	"sshmon/mesh/proto"
)

type peerRouteSnapshot struct {
	found, directOnly, hasVerifiedUDP, hasRelay, keyConflict bool
	peer                                                     proto.NodeInfo
	active                                                   *peerConnEntry
	meta                                                     peerRuntimeMeta
	relayVia                                                 string
	verifiedAddr                                             *net.UDPAddr
	directRTTAddr                                            *net.UDPAddr
	directRTT                                                time.Duration
	directRTTAt                                              time.Time
}

func isPeerConnLive(e *peerConnEntry) bool {
	return e != nil && !e.draining.Load() && (e.conn == nil || e.conn.Context().Err() == nil)
}

var errDirectDisabled = fmt.Errorf("%w: direct Mesh paths disabled by AIRTTY_DEBUG_RELAY_ONLY=1", conn.ErrPrivacyModeConflict)

func (d *Daemon) relayOnly() bool {
	return d.magicsock != nil && d.magicsock.relayOnly
}

func (d *Daemon) GetNetPreferences() proto.NetPreferences {
	d.stateMu.RLock()
	defer d.stateMu.RUnlock()
	out := d.netPrefs
	if len(d.netPrefs.PublicSTUNServers) > 0 {
		out.PublicSTUNServers = append([]string(nil), d.netPrefs.PublicSTUNServers...)
	}
	return out
}

// MagicSock cannot override the daemon preference that prevents relay selection and wakeup.
func (d *Daemon) effectiveDirectOnly(prefs proto.NetPreferences) bool {
	return prefs.DirectOnly && !d.relayOnly()
}

func (d *Daemon) snapshotPeerRoute(peerID string) peerRouteSnapshot {
	var snap peerRouteSnapshot
	d.connMu.Lock()
	if e := d.activeConns[peerID]; isPeerConnLive(e) {
		snap.active = e
	} else {
		incoming := d.incomingConns[peerID]
		for i := len(incoming) - 1; i >= 0; i-- {
			if e := incoming[i]; isPeerConnLive(e) {
				snap.active = e
				break
			}
		}
	}
	d.connMu.Unlock()

	var daemonHomeRelay string
	d.stateMu.RLock()
	snap.peer, snap.found = d.peers[peerID]
	snap.keyConflict = d.peerKeyConflict[peerID]
	snap.directOnly, daemonHomeRelay = d.effectiveDirectOnly(d.netPrefs), d.homeRelayID
	if meta := d.peerMeta[peerID]; meta != nil {
		snap.meta = *meta
	}
	d.stateMu.RUnlock()

	if d.magicsock != nil {
		snap.verifiedAddr, _, _, _, snap.hasVerifiedUDP =
			d.magicsock.VerifiedUDPPath(peerID, directPathFreshDuration)
		snap.directRTTAddr, snap.directRTT, snap.directRTTAt = d.magicsock.LastDirectRTT(peerID)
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
	for _, ep := range snap.peer.Endpoints {
		if strings.TrimSpace(ep.Addr) == "" {
			continue
		}
		if classifyPeerRoute(linkDirect, []proto.CandidateEndpoint{ep}, ep.Addr) == proto.RouteLAN {
			hasLAN = true
		} else {
			hasNonLAN = true
		}
	}
	var activeKind, verifiedKind proto.RouteKind
	if snap.active != nil {
		activeKind = classifyPeerRoute(snap.active.linkType, snap.peer.Endpoints, snap.active.remoteAddr)
	}
	if snap.hasVerifiedUDP {
		verifiedKind = classifyPeerRoute(linkDirect, snap.peer.Endpoints, snap.verifiedAddr.String())
	}

	return conn.PeerRouteState{
		Online:              snap.peer.Online,
		LAN:                 activeKind == proto.RouteLAN || verifiedKind == proto.RouteLAN || (snap.active == nil && hasLAN),
		Direct:              activeKind == proto.RouteMeshDirect || verifiedKind == proto.RouteMeshDirect || hasNonLAN,
		Relay:               !snap.directOnly && snap.hasRelay,
		RelayVia:            snap.relayVia,
		SupportsPeerMetrics: snap.peer.AllowHostMetrics,
		SupportsPeerPTY:     snap.peer.AllowHostPTY,
		SupportsHostSSH:     snap.peer.AllowHostSSH,
	}, true
}

func (d *Daemon) observedPeerRoute(snap peerRouteSnapshot, entry *peerConnEntry) *proto.RouteInfo {
	if entry == nil {
		return nil
	}
	route := nativePeerRoute(classifyPeerRoute(entry.linkType, snap.peer.Endpoints, entry.remoteAddr))
	if route.Kind == "" {
		return nil
	}
	route.ObservedAt = entry.observedAt.UTC().Truncate(time.Millisecond)
	if snap.meta.rttLink == entry.linkType && snap.meta.rttAddr == entry.remoteAddr && snap.meta.rttMillis > 0 {
		route.RTTms = int(snap.meta.rttMillis)
		route.ObservedAt = snap.meta.rttUpdatedAt.UTC().Truncate(time.Millisecond)
	}
	if entry.linkType == linkDirect && udpAddrEqual(snap.directRTTAddr, entry.remoteUDP) &&
		snap.directRTT > 0 && (route.RTTms < 0 || snap.directRTTAt.After(snap.meta.rttUpdatedAt)) {
		route.RTTms = int(directRTTMillis(int64(snap.directRTT)))
		route.ObservedAt = snap.directRTTAt.UTC().Truncate(time.Millisecond)
	}
	if ifName := d.magicsock.BoundInterfaceName(entry.remoteUDP); ifName != "" {
		route.BypassTUN, route.Interface = true, ifName
	}
	return &route
}

func nativePeerRoute(kind proto.RouteKind) proto.RouteInfo {
	return proto.RouteInfo{Kind: kind, Engine: proto.EngineNetd, RTTms: -1, PeerService: proto.PeerServicePeer}
}

// UpdateNetPreferences persists the Mesh settings before publishing them. netPrefsUpdateMu
// serializes Mesh preference writers, so the file write happens outside stateMu.
func (d *Daemon) UpdateNetPreferences(_ context.Context, prefs proto.NetPreferences) (proto.DaemonStatus, error) {
	d.netPrefsUpdateMu.Lock()
	defer d.netPrefsUpdateMu.Unlock()
	if err := saveNetPreferences(d.cfg.StateDir, prefs); err != nil {
		return d.BuildStatus(), err
	}
	// Only the daemon sees a new preference conflict after startup.
	if d.relayOnly() && prefs.DirectOnly && !d.GetNetPreferences().DirectOnly {
		log.Print("[netd] WARNING: AIRTTY_DEBUG_RELAY_ONLY=1 overrides the new DirectOnly preference until restart")
	}
	var serverURL string
	d.updateState(func(tx *stateTx) {
		tx.SetNetPrefs(prefs)
		serverURL = d.session.ServerURL
	})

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
	return d.BuildStatus(), nil
}

func platformCaps() conn.PlatformCaps {
	desktop := runtime.GOOS != "ios"
	return conn.PlatformCaps{
		OpenSSH:   desktop,
		BypassTUN: desktop,
	}
}
