//go:build windows

package netd

import (
	"net"
	"net/netip"
	"reflect"
	"testing"
	"time"
	"unsafe"

	"golang.org/x/sys/windows"
)

func TestWindowsMibIPForwardRow2Layout(t *testing.T) {
	// Windows SDK MIB_IPFORWARD_ROW2 is strictly 104 bytes on x86/x64/arm64.
	if got := unsafe.Sizeof(mibIPForwardRow2{}); got != 104 {
		t.Fatalf("sizeof(mibIPForwardRow2) = %d, want 104", got)
	}
	if !supportsPhysicalInterfaceBind() {
		t.Fatal("Windows must report supportsPhysicalInterfaceBind() == true")
	}
	if got := htonl32(0x0000000A); got != 0x0A000000 {
		t.Fatalf("htonl32(10) = 0x%08x, want 0x0a000000", got)
	}
}

func TestWindowsClassifyAdapterVirtualByIfTypeAndDescription(t *testing.T) {
	cases := []struct {
		name       string
		ifType     uint32
		tunnelType uint32
		friendly   string
		desc       string
		wantVirt   bool
	}{
		{"ClashMetaWintun", 53, 0, "Meta", "Wintun Userspace Tunnel", true},
		{"NekoRayWintun", 53, 0, "nekoray-tun", "Wintun Userspace Tunnel", true},
		{"OpenVPNTAP_Renamed", 6, 0, "以太网 2", "TAP-Windows Adapter V9", true},
		{"HyperVSwitch", 6, 0, "vEthernet (WSL)", "Hyper-V Virtual Ethernet Adapter", true},
		{"TunnelInterface", 131, 0, "MyTunnel", "Generic Tunnel", true},
		{"NonZeroTunnelType", 6, 1, "Ethernet 3", "Some NIC", true},
		{"PhysicalEthernet", 6, 0, "以太网", "Realtek PCIe GbE Family Controller", false},
		{"PhysicalWiFi", 71, 0, "WLAN", "Intel(R) Wi-Fi 6E AX211 160MHz", false},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			got := classifyWindowsAdapterVirtual(tc.ifType, tc.tunnelType, tc.friendly, tc.desc)
			if got != tc.wantVirt {
				t.Fatalf("classifyWindowsAdapterVirtual(%d,%d,%q,%q) = %v, want %v",
					tc.ifType, tc.tunnelType, tc.friendly, tc.desc, got, tc.wantVirt)
			}
		})
	}
}

func TestWindowsEffectiveMetricSortingAndDefaultRanking(t *testing.T) {
	// Physical WLAN appears FIRST in table order with routeMetric=0 + ifMetric=35 (eff=35),
	// while Wintun "Meta" appears SECOND with routeMetric=0 + ifMetric=5 (eff=5).
	// Effective metric sorting must place Meta before WLAN so bypass triggers reliably.
	v4 := []winMetricRoute{
		{entry: routeEntry{prefix: netip.MustParsePrefix("0.0.0.0/0"), iface: "WLAN", virtual: false}, effectiveMetric: 35},
		{entry: routeEntry{prefix: netip.MustParsePrefix("0.0.0.0/0"), iface: "以太网", virtual: false}, effectiveMetric: 15},
		{entry: routeEntry{prefix: netip.MustParsePrefix("0.0.0.0/0"), iface: "Meta", virtual: true}, effectiveMetric: 5},
		{entry: routeEntry{prefix: netip.MustParsePrefix("192.168.1.0/24"), iface: "WLAN", virtual: false}, effectiveMetric: 35},
		{entry: routeEntry{prefix: netip.MustParsePrefix("224.0.0.0/4"), iface: "vEthernet (WSL)", virtual: true}, effectiveMetric: 1},
	}

	snap := buildRoutingSnapshotFromWinRoutes(v4, nil)
	if !hasProxyTUN(snap.v4) {
		t.Fatal("expected Meta 0.0.0.0/0 to be detected as proxy TUN")
	}
	if !decideBypassForRoute(snap.v4, netip.MustParseAddr("139.224.194.32")) {
		t.Fatal("expected WAN IP to be bypassed when TUN has lower effective metric (5 < 15)")
	}
	if decideBypassForRoute(snap.v4, netip.MustParseAddr("192.168.1.25")) {
		t.Fatal("expected LAN IP on WLAN to keep normal routing")
	}
	// Primary physical default interfaces must exclude virtual Meta and rank Ethernet (15) ahead of WLAN (35).
	wantDef := []string{"以太网", "WLAN"}
	if !reflect.DeepEqual(snap.defV4, wantDef) {
		t.Fatalf("defV4 = %v, want %v", snap.defV4, wantDef)
	}

	// When physical NIC has lower effective metric than TUN, system already routes direct -> do NOT bypass.
	v4PhysicalWins := []winMetricRoute{
		{entry: routeEntry{prefix: netip.MustParsePrefix("0.0.0.0/0"), iface: "Meta", virtual: true}, effectiveMetric: 50},
		{entry: routeEntry{prefix: netip.MustParsePrefix("0.0.0.0/0"), iface: "以太网", virtual: false}, effectiveMetric: 10},
	}
	snapPhys := buildRoutingSnapshotFromWinRoutes(v4PhysicalWins, nil)
	if decideBypassForRoute(snapPhys.v4, netip.MustParseAddr("139.224.194.32")) {
		t.Fatal("must not bypass when physical interface has lower effective metric than TUN")
	}
}

func TestWindowsSockaddrRoundTripAndReadRoutingSnapshot(t *testing.T) {
	for _, s := range []string{"1.1.1.1", "139.224.194.32", "2001:4860:4860::8888"} {
		ip := netip.MustParseAddr(s)
		raw, ok := encodeWinSockaddrInet(ip)
		if !ok {
			t.Fatalf("encodeWinSockaddrInet(%s) failed", s)
		}
		got, ok := parseWinSockaddrInet(raw)
		if !ok || got != ip {
			t.Fatalf("sockaddr roundtrip(%s) = (%v, %v)", s, got, ok)
		}
	}

	snap := readRoutingSnapshot()
	if len(snap.v4) == 0 && len(snap.v6) == 0 {
		t.Fatal("expected at least one route from Windows GetIpForwardTable2")
	}
	// Querying GetBestRoute2 for a public IP must not panic and should return a valid route on hosts with internet routing.
	_, _ = lookupPlatformBestRoute(netip.MustParseAddr("1.1.1.1"))
}

func TestWindowsStrictRouteBlockedErrorsTripBypassGuard(t *testing.T) {
	if !isSocketBypassBlockedError(windows.WSAEACCES) {
		t.Fatal("WSAEACCES must be classified as socket bypass blocked error")
	}
	if !isSocketBypassBlockedError(windows.WSAENETUNREACH) {
		t.Fatal("WSAENETUNREACH must be classified as socket bypass blocked error")
	}

	now := time.Date(2026, 11, 26, 9, 0, 0, 0, time.UTC)
	g := udpBypassGuard{now: func() time.Time { return now }}
	g.OnBindStateChanged(true)
	wan := &net.UDPAddr{IP: net.IPv4(139, 224, 194, 32), Port: 3480}

	// First two errors stay below threshold.
	for i := 0; i < bypassSendErrThreshold-1; i++ {
		if trip, _ := g.OnSendResult(wan, windows.WSAEACCES, true); trip {
			t.Fatalf("unexpected trip on error #%d", i+1)
		}
	}
	// Third consecutive WSAEACCES trips circuit breaker immediately.
	trip, reason := g.OnSendResult(wan, windows.WSAEACCES, true)
	if !trip || reason == "" {
		t.Fatalf("expected WSAEACCES x%d to trip circuit breaker, got trip=%v reason=%q", bypassSendErrThreshold, trip, reason)
	}
	if !g.IsSuppressed() {
		t.Fatal("expected guard to enter suppression window after WSAEACCES trip")
	}
}

func TestWindowsSetUDPConnBoundInterface(t *testing.T) {
	conn, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4zero, Port: 0})
	if err != nil {
		t.Fatalf("listen udp4: %v", err)
	}
	defer conn.Close()

	// Binding to interface 0 (reset) and primary physical interface (if present) must not panic or error.
	setUDPConnBoundInterface(conn, false, 0)
	if idx, _ := selectPrimaryPhysicalInterface(false); idx > 0 {
		setUDPConnBoundInterface(conn, false, idx)
		setUDPConnBoundInterface(conn, false, 0)
	}

	_ = discoverLocalNonFakeDNSServers()
}
