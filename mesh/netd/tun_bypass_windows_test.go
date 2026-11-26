//go:build windows

package netd

import (
	"net"
	"net/netip"
	"testing"
	"unsafe"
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

func TestWindowsReadRoutingSnapshotAndProxyDetection(t *testing.T) {
	snap := readRoutingSnapshot()
	if len(snap.v4) == 0 && len(snap.v6) == 0 {
		t.Fatal("expected at least one route from Windows GetIpForwardTable2")
	}

	// Verify Windows proxy-TUN names are recognized as virtual interfaces without affecting physical NICs.
	for _, virt := range []string{"Clash", "Mihomo", "FlClash", "sing-box", "Wintun Userspace Tunnel", "vEthernet (Default Switch)"} {
		if !isVirtualInterfaceName(virt) {
			t.Fatalf("expected %q to be detected as virtual interface", virt)
		}
	}
	for _, phys := range []string{"WLAN", "Ethernet", "以太网", "en0"} {
		if isVirtualInterfaceName(phys) {
			t.Fatalf("expected physical interface %q NOT to be detected as virtual", phys)
		}
	}

	// Simulate Windows Clash TUN default route + physical WLAN route.
	simulated := []routeEntry{
		{prefix: netip.MustParsePrefix("0.0.0.0/0"), iface: "Clash"},
		{prefix: netip.MustParsePrefix("192.168.1.0/24"), iface: "WLAN"},
	}
	if !hasProxyTUN(simulated) {
		t.Fatal("expected Clash default route to be detected as proxy TUN")
	}
	if !decideBypassForRoute(simulated, netip.MustParseAddr("139.224.194.32")) {
		t.Fatal("expected WAN IP under Clash default route to be bypassed")
	}
	if decideBypassForRoute(simulated, netip.MustParseAddr("192.168.1.25")) {
		t.Fatal("expected LAN IP on WLAN to keep normal routing")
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
