package netd

import (
	"net/netip"
	"strings"

	"sshmon/mesh/proto"
)

// peerLinkType classifies the transport for internal dialing and migration decisions.
type peerLinkType string

const (
	linkDisconnected peerLinkType = "disconnected"
	linkDirect       peerLinkType = "direct"
	linkRelay        peerLinkType = "relay"
)

// classifyPeerRoute translates the actual Mesh path into the wire route kind.
func classifyPeerRoute(link peerLinkType, endpoints []proto.CandidateEndpoint, remoteAddr string) proto.RouteKind {
	switch link {
	case linkRelay:
		return proto.RouteMeshRelay
	case linkDirect:
		if remote, ok := parseCanonicalAddrPort(remoteAddr); ok {
			if ip := remote.Addr(); ip.IsPrivate() || ip.IsLinkLocalUnicast() {
				return proto.RouteLAN
			}
			for _, ep := range endpoints {
				if !strings.EqualFold(strings.TrimSpace(ep.Kind), "lan") {
					continue
				}
				if addr, ok := parseCanonicalAddrPort(ep.Addr); ok && addr == remote {
					return proto.RouteLAN
				}
			}
		}
		return proto.RouteMeshDirect
	default:
		return ""
	}
}

func parseCanonicalAddrPort(raw string) (netip.AddrPort, bool) {
	if ap, err := netip.ParseAddrPort(strings.TrimSpace(raw)); err == nil {
		return netip.AddrPortFrom(ap.Addr().Unmap(), ap.Port()), true
	}
	return netip.AddrPort{}, false
}
