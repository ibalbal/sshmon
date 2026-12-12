package netd

import (
	"testing"

	"sshmon/mesh/proto"
)

func TestPeerRouteKindDecisionTable(t *testing.T) {
	cases := []struct {
		name      string
		link      peerLinkType
		addr      string
		endpoints []proto.CandidateEndpoint
		want      proto.RouteKind
	}{
		{name: "disconnected", link: linkDisconnected},
		{name: "no connection", addr: "192.168.1.10:41829"},
		{name: "relay with private address", link: linkRelay, addr: "192.168.1.10:41829", want: proto.RouteMeshRelay},
		{name: "direct matching LAN endpoint", link: linkDirect, addr: "198.51.100.10:41829", endpoints: []proto.CandidateEndpoint{
			{Addr: "198.51.100.10:41829", Kind: "lan"},
		}, want: proto.RouteLAN},
		{name: "direct different port", link: linkDirect, addr: "198.51.100.10:41829", endpoints: []proto.CandidateEndpoint{
			{Addr: "198.51.100.10:41830", Kind: "lan"},
		}, want: proto.RouteMeshDirect},
		{name: "direct matching STUN endpoint", link: linkDirect, addr: "198.51.100.10:41829", endpoints: []proto.CandidateEndpoint{
			{Addr: "198.51.100.10:41829", Kind: "stun4"},
		}, want: proto.RouteMeshDirect},
		{name: "direct private IPv4", link: linkDirect, addr: "172.20.1.10:41829", want: proto.RouteLAN},
		{name: "direct private mapped IPv4", link: linkDirect, addr: "[::ffff:192.168.1.10]:41829", want: proto.RouteLAN},
		{name: "direct private IPv6", link: linkDirect, addr: "[fd12:3456::1]:41829", want: proto.RouteLAN},
		{name: "direct link-local IPv4", link: linkDirect, addr: "169.254.1.10:41829", want: proto.RouteLAN},
		{name: "direct link-local mapped IPv4", link: linkDirect, addr: "[::ffff:169.254.1.10]:41829", want: proto.RouteLAN},
		{name: "direct link-local IPv6 with zone", link: linkDirect, addr: "[fe80::1%en0]:41829", want: proto.RouteLAN},
		{name: "direct upper link-local IPv6", link: linkDirect, addr: "[febf::1]:41829", want: proto.RouteLAN},
		{name: "direct outside link-local IPv6", link: linkDirect, addr: "[fec0::1]:41829", want: proto.RouteMeshDirect},
		{name: "relay with link-local address", link: linkRelay, addr: "169.254.1.10:41829", want: proto.RouteMeshRelay},
		{name: "direct public IPv4", link: linkDirect, addr: "203.0.113.5:41829", want: proto.RouteMeshDirect},
		{name: "direct global IPv6", link: linkDirect, addr: "[2001:db8::5]:41829", want: proto.RouteMeshDirect},
		{name: "direct without address", link: linkDirect, want: proto.RouteMeshDirect},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			if got := classifyPeerRoute(tc.link, tc.endpoints, tc.addr); got != tc.want {
				t.Fatalf("kind = %q, want %q", got, tc.want)
			}
		})
	}
}
