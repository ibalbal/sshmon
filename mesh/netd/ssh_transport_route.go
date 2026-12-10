package netd

import "sshmon/mesh/proto"

func (c *peerSubnetNetConn) ObserveMeshRoute() (proto.RouteInfo, <-chan struct{}) {
	if c.daemon == nil {
		return proto.RouteInfo{}, nil
	}
	entry, changed := c.routeTransport()
	if entry == nil {
		return proto.RouteInfo{}, changed
	}
	if route := c.daemon.peerRouteInfoForEntry(c.peerID, entry, entry.linkType); route != nil {
		return *route, changed
	}
	return proto.RouteInfo{}, changed
}

func (ts *trackedStream) routeTransport() (*peerConnEntry, <-chan struct{}) {
	if ts == nil {
		return nil, nil
	}
	c := ts.resumable
	if c == nil {
		return ts.entry, nil
	}
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.activeLeg == nil || c.localClosed {
		return nil, c.routeChanged
	}
	return c.activeLeg.entry, c.routeChanged
}

func (d *Daemon) peerRouteInfoForEntry(peerID string, entry *peerConnEntry, fallbackLink proto.LinkType) *proto.RouteInfo {
	snap := d.snapshotPeerRoute(peerID)
	if entry != nil {
		snap.activeLink, snap.hasActiveConn = entry.linkType, true
		snap.activePathTier, snap.activeRemoteUDP, snap.activeRemoteAddr = entry.pathTier, entry.remoteUDP, entry.remoteAddr
		if snap.metaLink != entry.linkType || snap.metaRemoteAddr != entry.remoteAddr {
			snap.metaRTT = -1
		}
	}
	return d.peerRouteInfo(peerID, fallbackLink, snap)
}
