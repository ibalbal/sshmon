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
	if route := c.daemon.peerRouteInfoForEntry(c.peerID, entry); route != nil {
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

func (d *Daemon) peerRouteInfoForEntry(peerID string, entry *peerConnEntry) *proto.RouteInfo {
	snap := d.snapshotPeerRoute(peerID)
	route := d.observedPeerRoute(snap, entry)
	if route != nil {
		route.Via = []string{peerID}
		if route.Kind == proto.RouteMeshRelay && snap.relayVia != "" {
			route.Via = []string{snap.relayVia, peerID}
		}
	}
	return route
}
