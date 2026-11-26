package netd

import (
	"bytes"
	"context"
	"io"
	"net"
	"net/netip"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
	"time"
)

func TestIsFakeIP(t *testing.T) {
	yes := []string{"198.18.0.1", "198.18.2.75", "198.19.255.254", "::ffff:198.18.2.60"}
	for _, s := range yes {
		if !isFakeIP(netip.MustParseAddr(s)) {
			t.Fatalf("expected %s to be detected as Fake-IP", s)
		}
	}
	no := []string{"139.224.194.32", "192.168.1.1", "10.0.0.1", "127.0.0.1", "198.17.255.255", "198.20.0.1", "2001:db8::1", "::1"}
	for _, s := range no {
		if isFakeIP(netip.MustParseAddr(s)) {
			t.Fatalf("expected %s NOT to be detected as Fake-IP", s)
		}
	}
}

func TestParseNetstatDefaultPhysicalInterfaces(t *testing.T) {
	sample := `Routing tables

Internet:
Destination        Gateway            Flags               Netif Expire
default            link#22            UCSg                utun4
default            192.168.1.1        UGScIg                en0
default            10.10.3.1          UGScIg                en5
127                127.0.0.1          UCS                   lo0
198.18/15          link#22            UCS                 utun4
`
	got := parseNetstatDefaultPhysicalInterfaces(sample)
	want := []string{"en0", "en5"}
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("parseNetstatDefaultPhysicalInterfaces = %v, want %v", got, want)
	}
}

func TestParseScutilRealDNSServers(t *testing.T) {
	sample := `DNS configuration

resolver #1
  nameserver[0] : 198.18.0.2
  nameserver[1] : 127.0.0.1
  nameserver[2] : ::1
  nameserver[3] : 192.168.1.1
  nameserver[4] : 223.5.5.5
  nameserver[5] : fe80::1%en0
  if_index : 14 (en0)
`
	got := parseScutilRealDNSServers(sample)
	want := []string{"192.168.1.1:53", "223.5.5.5:53"}
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("parseScutilRealDNSServers = %v, want %v", got, want)
	}
}

func TestSelectPhysicalInterfaceFromList(t *testing.T) {
	ifaces := []physicalIfaceInfo{
		{
			Index:       6,
			Name:        "en0",
			IPv4:        []netip.Prefix{netip.MustParsePrefix("192.168.1.50/24")},
			IsDefaultV4: true,
			DefaultRank: 0,
		},
		{
			Index:       12,
			Name:        "en5",
			IPv4:        []netip.Prefix{netip.MustParsePrefix("10.10.3.20/24")},
			IsDefaultV4: false,
			DefaultRank: 1000,
		},
	}

	// Loopback and Fake-IP must NEVER bind to a physical NIC.
	if idx, name := selectPhysicalInterfaceFromList(ifaces, netip.MustParseAddr("127.0.0.1"), false); idx != 0 || name != "" {
		t.Fatalf("loopback must not bind to physical NIC, got (%d, %q)", idx, name)
	}
	if idx, name := selectPhysicalInterfaceFromList(ifaces, netip.MustParseAddr("::1"), true); idx != 0 || name != "" {
		t.Fatalf("ipv6 loopback must not bind to physical NIC, got (%d, %q)", idx, name)
	}
	if idx, name := selectPhysicalInterfaceFromList(ifaces, netip.MustParseAddr("198.18.2.75"), false); idx != 0 || name != "" {
		t.Fatalf("Fake-IP must not bind to physical NIC, got (%d, %q)", idx, name)
	}

	// Direct LAN subnet match selects the matching physical NIC (dual-NIC safe).
	if idx, name := selectPhysicalInterfaceFromList(ifaces, netip.MustParseAddr("10.10.3.2"), false); idx != 12 || name != "en5" {
		t.Fatalf("expected direct subnet match en5(12), got (%d, %q)", idx, name)
	}
	if idx, name := selectPhysicalInterfaceFromList(ifaces, netip.MustParseAddr("192.168.1.99"), false); idx != 6 || name != "en0" {
		t.Fatalf("expected direct subnet match en0(6), got (%d, %q)", idx, name)
	}

	// Public WAN IP selects primary default physical NIC.
	if idx, name := selectPhysicalInterfaceFromList(ifaces, netip.MustParseAddr("139.224.194.32"), false); idx != 6 || name != "en0" {
		t.Fatalf("expected primary default physical NIC en0(6), got (%d, %q)", idx, name)
	}

	// Physical NIC without a default route (e.g. Ethernet carrier under PPPoE):
	// public WAN target and primary-default lookup must return (0, ""), while same-subnet target still matches.
	noDefaultIfaces := []physicalIfaceInfo{
		{
			Index:       12,
			Name:        "en5",
			IPv4:        []netip.Prefix{netip.MustParsePrefix("10.10.3.20/24")},
			IsDefaultV4: false,
			DefaultRank: 1000,
		},
	}
	if idx, name := selectPhysicalInterfaceFromList(noDefaultIfaces, netip.MustParseAddr("139.224.194.32"), false); idx != 0 || name != "" {
		t.Fatalf("public WAN target with no physical default route must return (0, \"\"), got (%d, %q)", idx, name)
	}
	if idx, name := selectPhysicalInterfaceFromList(noDefaultIfaces, netip.Addr{}, false); idx != 0 || name != "" {
		t.Fatalf("primary physical default with no default route must return (0, \"\"), got (%d, %q)", idx, name)
	}
	if idx, name := selectPhysicalInterfaceFromList(noDefaultIfaces, netip.MustParseAddr("10.10.3.99"), false); idx != 12 || name != "en5" {
		t.Fatalf("same-subnet target on non-default physical NIC must still match en5(12), got (%d, %q)", idx, name)
	}
}

func TestLoadNetPreferencesInheritsBypassTUNDefault(t *testing.T) {
	dir := t.TempDir()
	// Legacy JSON saved before bypassTun existed must default to true.
	legacy := []byte(`{"enablePortMap":true,"enablePublicStun":false,"directOnly":true}`)
	if err := os.WriteFile(filepath.Join(dir, netPrefsFile), legacy, 0600); err != nil {
		t.Fatal(err)
	}
	got := loadNetPreferences(dir)
	if !got.BypassTUN || !got.EnablePortMap || got.EnablePublicSTUN || !got.DirectOnly {
		t.Fatalf("unexpected legacy NetPreferences load: %+v", got)
	}

	// Explicit bypassTun=false must be respected.
	explicitOff := []byte(`{"enablePortMap":true,"enablePublicStun":true,"directOnly":false,"bypassTun":false}`)
	if err := os.WriteFile(filepath.Join(dir, netPrefsFile), explicitOff, 0600); err != nil {
		t.Fatal(err)
	}
	gotOff := loadNetPreferences(dir)
	if gotOff.BypassTUN {
		t.Fatalf("expected explicit bypassTun=false to be preserved, got %+v", gotOff)
	}
}

func TestRunDirectDialLoopbackEndToEnd(t *testing.T) {
	// Invalid targets must fail closed immediately.
	if err := RunDirectDial(context.Background(), "not-a-host-port", 5, strings.NewReader(""), io.Discard); err == nil {
		t.Fatal("expected error for invalid target")
	}
	if err := RunDirectDial(context.Background(), "127.0.0.1:0", 5, strings.NewReader(""), io.Discard); err == nil {
		t.Fatal("expected error for port 0")
	}

	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("listen loopback tcp: %v", err)
	}
	defer ln.Close()

	go func() {
		conn, aerr := ln.Accept()
		if aerr != nil {
			return
		}
		defer conn.Close()
		_, _ = io.Copy(conn, conn)
	}()

	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()

	payload := "SSH-2.0-OpenSSH_direct_dial_test\r\n"
	var out bytes.Buffer
	if err := RunDirectDial(ctx, ln.Addr().String(), 5, strings.NewReader(payload), &out); err != nil {
		t.Fatalf("RunDirectDial loopback failed: %v", err)
	}
	if out.String() != payload {
		t.Fatalf("echo mismatch: got %q, want %q", out.String(), payload)
	}
}

// Real macOS table captured with a proxy TUN (utun4) active: broad split routes on utun4,
// private ranges excluded to en0, scoped (I) defaults and cloned (W) host routes present.
const sampleProxyTUNTable = `Routing tables

Internet:
Destination        Gateway            Flags               Netif Expire
default            link#31            UCSg                utun4
default            192.168.10.1       UGScIg                en0
default            link#24            UCSIg           bridge100      !
1                  link#31            UCS                 utun4
2/7                link#31            UCS                 utun4
4/6                link#31            UCS                 utun4
8/5                link#31            UCS                 utun4
8.8.8.8            link#31            UHW3I               utun4     10
10                 192.168.10.1       UGSc                  en0
16/4               link#31            UCS                 utun4
32/3               link#31            UCS                 utun4
64/2               link#31            UCS                 utun4
100.64/10          192.168.10.1       UGSc                  en0
127                127.0.0.1          UCS                   lo0
128.0/1            link#31            UCS                 utun4
192.168.10         link#14            UCS                   en0      !
198.18/15          link#31            UCS                 utun4
`

func TestParseNetstatDestination(t *testing.T) {
	cases := map[string]string{
		"default":    "0.0.0.0/0",
		"10":         "10.0.0.0/8",
		"2/7":        "2.0.0.0/7",
		"128.0/1":    "128.0.0.0/1",
		"100.64/10":  "100.64.0.0/10",
		"192.168.10": "192.168.10.0/24",
		"8.8.8.8":    "8.8.8.8/32",
	}
	for in, want := range cases {
		got, ok := parseNetstatDestination(in, false)
		if !ok || got.String() != want {
			t.Fatalf("parseNetstatDestination(%q) = %v,%v want %s", in, got, ok, want)
		}
	}
	if got, ok := parseNetstatDestination("fe80::%lo0/64", true); !ok || got.String() != "fe80::/64" {
		t.Fatalf("v6 zone parse = %v,%v", got, ok)
	}
}

func TestDecideBypassForProxyTUN(t *testing.T) {
	entries := parseNetstatRoutes(sampleProxyTUNTable, false)
	bypass := []string{"139.224.194.32", "1.1.1.1", "8.8.8.8", "223.5.5.5"}
	for _, s := range bypass {
		if !decideBypassForRoute(entries, netip.MustParseAddr(s)) {
			t.Fatalf("%s is routed into proxy TUN and must be bypassed", s)
		}
	}
	// Already physical (LAN / excluded private ranges), loopback and Fake-IP: never touched.
	keep := []string{"192.168.10.20", "10.1.2.3", "100.100.1.1", "127.0.0.1", "198.18.0.5"}
	for _, s := range keep {
		if decideBypassForRoute(entries, netip.MustParseAddr(s)) {
			t.Fatalf("%s must keep system routing", s)
		}
	}
}

func TestDecideBypassLeavesRealVPNsAlone(t *testing.T) {
	// Corporate split-tunnel VPN: only specific networks on utun2, internet via en0.
	splitVPN := parseNetstatRoutes(`Destination Gateway Flags Netif Expire
default            192.168.1.1        UGScg                 en0
10.20              link#20            UCS                 utun2
172.16/12          link#20            UCS                 utun2
`, false)
	for _, s := range []string{"10.20.1.5", "172.16.3.4", "139.224.194.32"} {
		if decideBypassForRoute(splitVPN, netip.MustParseAddr(s)) {
			t.Fatalf("split VPN target %s must not be bypassed", s)
		}
	}

	// Tailscale with an exit node: default via utun but 100.64/10 peers must stay on the tunnel.
	exitNode := parseNetstatRoutes(`Destination Gateway Flags Netif Expire
default            link#30            UCSg                utun6
default            192.168.1.1        UGScIg                en0
100.64/10          link#30            UCS                 utun6
`, false)
	if decideBypassForRoute(exitNode, netip.MustParseAddr("100.101.5.6")) {
		t.Fatal("tailscale peer must stay on the tunnel")
	}
	if !decideBypassForRoute(exitNode, netip.MustParseAddr("139.224.194.32")) {
		t.Fatal("public server behind a default-route TUN should be bypassed")
	}
}

func TestHasProxyTUNIsGlobalNotPerProbe(t *testing.T) {
	// Even when the server IP / a DNS IP is explicitly routed direct via en0, a proxy TUN is present,
	// so MagicSock's shared UDP socket must still be pinned for other peers.
	table := sampleProxyTUNTable + "139.224.194.32     192.168.10.1       UGHS                  en0\n223.5.5.5          192.168.10.1       UGHS                  en0\n"
	entries := parseNetstatRoutes(table, false)
	if decideBypassForRoute(entries, netip.MustParseAddr("139.224.194.32")) {
		t.Fatal("explicitly direct-routed server IP should not need per-dial bypass")
	}
	if !hasProxyTUN(entries) {
		t.Fatal("proxy TUN must still be detected for the shared mesh UDP socket")
	}
	splitVPN := parseNetstatRoutes(`Destination Gateway Flags Netif Expire
default            192.168.1.1        UGScg                 en0
10                 link#20            UCS                 utun2
100.64/10          link#21            UCS                 utun3
`, false)
	if hasProxyTUN(splitVPN) {
		t.Fatal("split-tunnel VPNs (10/8, 100.64/10) are not proxy TUNs")
	}
}

func TestMulticastAndReservedRoutesDoNotTriggerProxyTUN(t *testing.T) {
	// Verify broad-unicast classifier directly.
	for _, broad := range []string{"0.0.0.0/0", "0.0.0.0/1", "128.0.0.0/1", "2.0.0.0/7", "64.0.0.0/2", "::/0", "::/1", "2000::/3"} {
		if !isBroadUnicastPrefix(netip.MustParsePrefix(broad)) {
			t.Fatalf("expected %s to be classified as broad unicast", broad)
		}
	}
	for _, nonBroad := range []string{"224.0.0.0/4", "240.0.0.0/4", "255.255.255.255/32", "ff00::/8", "fe80::/10", "10.0.0.0/8", "100.64.0.0/10", "203.0.113.0/24"} {
		if isBroadUnicastPrefix(netip.MustParsePrefix(nonBroad)) {
			t.Fatalf("expected %s NOT to be classified as broad unicast", nonBroad)
		}
	}

	// Case 1: Windows machine with WSL/Hyper-V virtual switch (only multicast 224.0.0.0/4 + private subnet) and no proxy.
	wslOnly := []routeEntry{
		{prefix: netip.MustParsePrefix("0.0.0.0/0"), iface: "WLAN", virtual: false},
		{prefix: netip.MustParsePrefix("172.24.0.0/20"), iface: "vEthernet (WSL)", virtual: true},
		{prefix: netip.MustParsePrefix("224.0.0.0/4"), iface: "vEthernet (WSL)", virtual: true},
		{prefix: netip.MustParsePrefix("255.255.255.255/32"), iface: "vEthernet (WSL)", virtual: true},
	}
	if hasProxyTUN(wslOnly) {
		t.Fatal("WSL/Hyper-V multicast route 224.0.0.0/4 must NOT trigger hasProxyTUN")
	}
	if decideBypassForRoute(wslOnly, netip.MustParseAddr("139.224.194.32")) {
		t.Fatal("normal WAN traffic over physical WLAN must not be bypassed")
	}

	// Case 2: Corporate split-tunnel VPN routing a public block (203.0.113.0/24) plus standard multicast 224.0.0.0/4.
	corpVPN := []routeEntry{
		{prefix: netip.MustParsePrefix("0.0.0.0/0"), iface: "WLAN", virtual: false},
		{prefix: netip.MustParsePrefix("203.0.113.0/24"), iface: "utun3", virtual: true},
		{prefix: netip.MustParsePrefix("224.0.0.0/4"), iface: "utun3", virtual: true},
	}
	if hasProxyTUN(corpVPN) {
		t.Fatal("corporate split VPN with 224.0.0.0/4 must NOT be classified as proxy TUN")
	}
	if decideBypassForRoute(corpVPN, netip.MustParseAddr("203.0.113.50")) {
		t.Fatal("corporate VPN public route must NOT be bypassed")
	}
}

func TestVirtualRouteFlagOverridesUserRenamedInterface(t *testing.T) {
	// A TUN/TAP adapter renamed to "以太网 2" or "Meta" is marked virtual:true by the OS adapter layer.
	entries := []routeEntry{
		{prefix: netip.MustParsePrefix("0.0.0.0/0"), iface: "以太网 2", virtual: true},
		{prefix: netip.MustParsePrefix("0.0.0.0/0"), iface: "以太网", virtual: false},
	}
	if !hasProxyTUN(entries) {
		t.Fatal("renamed virtual adapter owning 0.0.0.0/0 must be detected as proxy TUN via virtual flag")
	}
	if !decideBypassForRoute(entries, netip.MustParseAddr("139.224.194.32")) {
		t.Fatal("public IP routed into renamed virtual adapter must be bypassed")
	}
}

func TestUDPBypassGuardBlackholeAndRecovery(t *testing.T) {
	now := time.Date(2026, 11, 26, 9, 0, 0, 0, time.UTC)
	g := udpBypassGuard{now: func() time.Time { return now }}

	wan := &net.UDPAddr{IP: net.IPv4(139, 224, 194, 32), Port: 3480}
	loopback := &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 3480}

	g.OnBindStateChanged(true)
	// Loopback receive must not count as external reachability.
	g.OnReceive(loopback)

	for i := 0; i < bypassMinProbesForHole; i++ {
		if trip, _ := g.OnSendResult(wan, nil, true); trip {
			t.Fatal("successful sends must not trip immediately")
		}
	}

	// Before blackhole window elapses -> must not trip yet.
	now = now.Add(bypassBlackholeWindow - time.Second)
	if trip, _ := g.CheckBlackhole(); trip {
		t.Fatal("must not trip before blackhole window elapses")
	}

	// After blackhole window with 0 external responses -> trips and suppresses for bypassSuppressDuration.
	now = now.Add(2 * time.Second)
	trip, reason := g.CheckBlackhole()
	if !trip || reason == "" {
		t.Fatalf("expected blackhole circuit breaker to trip, got trip=%v reason=%q", trip, reason)
	}
	if !g.IsSuppressed() {
		t.Fatal("expected guard to be suppressed after trip")
	}

	// Network change reset immediately clears suppression.
	g.Reset()
	if g.IsSuppressed() {
		t.Fatal("expected Reset() to clear suppression immediately")
	}

	// External receive while bound prevents blackhole trip even after long duration.
	g.OnBindStateChanged(true)
	for i := 0; i < bypassMinProbesForHole; i++ {
		g.OnSendResult(wan, nil, true)
	}
	g.OnReceive(wan)
	now = now.Add(time.Minute)
	if trip, _ := g.CheckBlackhole(); trip {
		t.Fatal("external UDP receive proves binding is healthy; must not trip blackhole")
	}
}

func TestUDPBypassGuardSendErrorsAndReset(t *testing.T) {
	now := time.Date(2026, 11, 26, 9, 0, 0, 0, time.UTC)
	g := udpBypassGuard{now: func() time.Time { return now }}
	wan := &net.UDPAddr{IP: net.IPv4(139, 224, 194, 32), Port: 3480}

	g.OnBindStateChanged(true)

	// Unreachable errors (e.g. IPv6 candidates on IPv4-only network) must NEVER trip the guard.
	for i := 0; i < 10; i++ {
		if trip, _ := g.OnSendResult(wan, testBypassUnreachableErr, true); trip {
			t.Fatalf("EHOSTUNREACH/WSAEHOSTUNREACH #%d must not trip bypass guard", i+1)
		}
		if trip, _ := g.OnSendResult(wan, testBypassNetUnreachErr, true); trip {
			t.Fatalf("ENETUNREACH/WSAENETUNREACH #%d must not trip bypass guard", i+1)
		}
	}
	if g.IsSuppressed() {
		t.Fatal("unreachable errors must not put guard into suppression")
	}

	// Two blocked errors followed by one successful send must clear consecutive error counter.
	for i := 0; i < bypassSendErrThreshold-1; i++ {
		if trip, _ := g.OnSendResult(wan, testBypassBlockedErr, true); trip {
			t.Fatalf("unexpected trip on blocked error #%d", i+1)
		}
	}
	if trip, _ := g.OnSendResult(wan, nil, false); trip {
		t.Fatal("successful send must not trip guard")
	}
	for i := 0; i < bypassSendErrThreshold-1; i++ {
		if trip, _ := g.OnSendResult(wan, testBypassBlockedErr, true); trip {
			t.Fatalf("counter should have been reset by success; unexpected trip on #%d", i+1)
		}
	}
	// Third consecutive blocked error triggers suppression.
	trip, reason := g.OnSendResult(wan, testBypassBlockedErr, true)
	if !trip || reason == "" {
		t.Fatalf("expected %d consecutive blocked errors to trip guard, got trip=%v reason=%q", bypassSendErrThreshold, trip, reason)
	}
	if !g.IsSuppressed() {
		t.Fatal("expected guard to be suppressed after blocked error trip")
	}

	// Unbound guard ignores send errors.
	g2 := udpBypassGuard{now: func() time.Time { return now }}
	for i := 0; i < bypassSendErrThreshold+2; i++ {
		if trip, _ := g2.OnSendResult(wan, testBypassBlockedErr, true); trip {
			t.Fatal("unbound guard must not trip")
		}
	}
}

func TestPPPoEFallbackAndPhysicalDefaultGuard(t *testing.T) {
	// Scenario 1 (macOS PPPoE / generic virtual default with no physical default):
	// default -> ppp0, 192.168.1/24 -> en0 (no default route on en0).
	pppoeMacTable := `Destination Gateway Flags Netif Expire
default            link#20            UCSg                ppp0
192.168.1          link#14            UCS                 en0
`
	pppoeSnap := routingSnapshot{
		v4:    parseNetstatRoutes(pppoeMacTable, false),
		defV4: parseNetstatDefaultPhysicalInterfaces(pppoeMacTable),
	}
	if len(pppoeSnap.defV4) != 0 {
		t.Fatalf("expected empty defV4 for ppp0-only default, got %v", pppoeSnap.defV4)
	}
	en0Carrier := []physicalIfaceInfo{
		{
			Index:       6,
			Name:        "en0",
			IPv4:        []netip.Prefix{netip.MustParsePrefix("192.168.1.50/24")},
			IsDefaultV4: false,
			DefaultRank: 1000,
		},
	}
	if shouldBypassForSnapshot(pppoeSnap, netip.MustParseAddr("139.224.194.32")) {
		t.Fatal("PPPoE without a physical default route must NOT bypass")
	}
	if idx := meshUDPBindInterfaceForSnapshot(pppoeSnap, en0Carrier, false); idx != 0 {
		t.Fatalf("PPPoE without a physical default route must return mesh bind index 0, got %d", idx)
	}

	// Scenario 2 (Windows PPPoE classified as physical uplink, even if FriendlyName starts with "PPPoE"):
	// No proxy TUN -> must NOT bypass.
	winPPPoEOnly := routingSnapshot{
		v4: []routeEntry{
			{prefix: netip.MustParsePrefix("0.0.0.0/0"), iface: "PPPoE", virtual: false, classified: true},
			{prefix: netip.MustParsePrefix("192.168.1.0/24"), iface: "以太网", virtual: false, classified: true},
		},
		defV4: []string{"PPPoE"},
	}
	winPPPoEIfaces := []physicalIfaceInfo{
		{
			Index:       22,
			Name:        "PPPoE",
			IPv4:        []netip.Prefix{netip.MustParsePrefix("114.222.10.5/32")},
			IsDefaultV4: true,
			DefaultRank: 0,
		},
		{
			Index:       8,
			Name:        "以太网",
			IPv4:        []netip.Prefix{netip.MustParsePrefix("192.168.1.10/24")},
			IsDefaultV4: false,
			DefaultRank: 1000,
		},
	}
	if hasProxyTUN(winPPPoEOnly.v4) {
		t.Fatal("classified physical PPPoE uplink must NOT trigger hasProxyTUN")
	}
	if shouldBypassForSnapshot(winPPPoEOnly, netip.MustParseAddr("139.224.194.32")) {
		t.Fatal("PPPoE without proxy TUN must NOT bypass")
	}
	if idx := meshUDPBindInterfaceForSnapshot(winPPPoEOnly, winPPPoEIfaces, false); idx != 0 {
		t.Fatalf("PPPoE without proxy TUN must not bind UDP, got %d", idx)
	}

	// Scenario 3 (Windows PPPoE + Clash TUN): bypass MUST pin to PPPoE (index 22), NOT carrier Ethernet (index 8).
	winPPPoEWithClash := routingSnapshot{
		v4: []routeEntry{
			{prefix: netip.MustParsePrefix("0.0.0.0/0"), iface: "Meta", virtual: true, classified: true},
			{prefix: netip.MustParsePrefix("0.0.0.0/0"), iface: "PPPoE", virtual: false, classified: true},
			{prefix: netip.MustParsePrefix("192.168.1.0/24"), iface: "以太网", virtual: false, classified: true},
		},
		defV4: []string{"PPPoE"},
	}
	if !shouldBypassForSnapshot(winPPPoEWithClash, netip.MustParseAddr("139.224.194.32")) {
		t.Fatal("PPPoE + Clash TUN must bypass public WAN target")
	}
	if idx := meshUDPBindInterfaceForSnapshot(winPPPoEWithClash, winPPPoEIfaces, false); idx != 22 {
		t.Fatalf("PPPoE + Clash TUN must bind UDP to PPPoE (22), got %d", idx)
	}
	if idx, name := selectPhysicalInterfaceFromList(winPPPoEIfaces, netip.MustParseAddr("139.224.194.32"), false); idx != 22 || name != "PPPoE" {
		t.Fatalf("PPPoE + Clash TUN must select PPPoE (22) for WAN target, got (%d, %q)", idx, name)
	}

	// Scenario 4 (macOS proxy TUN regression): 139.224.194.32 / 1.1.1.1 bypass, 192.168.x / 100.64.x keep OS route.
	macProxySnap := routingSnapshot{
		v4:    parseNetstatRoutes(sampleProxyTUNTable, false),
		defV4: parseNetstatDefaultPhysicalInterfaces(sampleProxyTUNTable),
	}
	for _, wan := range []string{"139.224.194.32", "1.1.1.1"} {
		if !shouldBypassForSnapshot(macProxySnap, netip.MustParseAddr(wan)) {
			t.Fatalf("macOS proxy TUN regression: expected %s to bypass", wan)
		}
	}
	for _, local := range []string{"192.168.10.20", "100.64.5.6"} {
		if shouldBypassForSnapshot(macProxySnap, netip.MustParseAddr(local)) {
			t.Fatalf("macOS proxy TUN regression: expected %s to stay on system route", local)
		}
	}
	macIfaces := []physicalIfaceInfo{
		{
			Index:       6,
			Name:        "en0",
			IPv4:        []netip.Prefix{netip.MustParsePrefix("192.168.10.50/24")},
			IsDefaultV4: true,
			DefaultRank: 0,
		},
	}
	if idx := meshUDPBindInterfaceForSnapshot(macProxySnap, macIfaces, false); idx != 6 {
		t.Fatalf("macOS proxy TUN regression: expected mesh bind en0(6), got %d", idx)
	}
}

func TestUDPBypassGuardResetIfRouteChanged(t *testing.T) {
	now := time.Date(2026, 11, 26, 9, 0, 0, 0, time.UTC)
	g := udpBypassGuard{now: func() time.Time { return now }}
	wan := &net.UDPAddr{IP: net.IPv4(139, 224, 194, 32), Port: 3480}

	baseSnap := routingSnapshot{
		v4: []routeEntry{
			{prefix: netip.MustParsePrefix("0.0.0.0/0"), iface: "sing-box", virtual: true, classified: true},
			{prefix: netip.MustParsePrefix("0.0.0.0/0"), iface: "WLAN", virtual: false, classified: true},
		},
		defV4: []string{"WLAN"},
	}
	// Adding Hyper-V / WSL virtual switch with multicast + private subnet must NOT change signature.
	wslChurnSnap := routingSnapshot{
		v4: append(append([]routeEntry(nil), baseSnap.v4...),
			routeEntry{prefix: netip.MustParsePrefix("172.24.0.0/20"), iface: "vEthernet (WSL)", virtual: true, classified: true},
			routeEntry{prefix: netip.MustParsePrefix("224.0.0.0/4"), iface: "vEthernet (WSL)", virtual: true, classified: true},
		),
		defV4: []string{"WLAN"},
	}
	baseSig := routingBypassFamilySignature(baseSnap, false)
	wslSig := routingBypassFamilySignature(wslChurnSnap, false)
	if baseSig != wslSig {
		t.Fatalf("WSL churn must not change routing signature: base=%q wsl=%q", baseSig, wslSig)
	}

	g.SetActiveRouteSignature(baseSig)
	g.OnBindStateChanged(true)
	for i := 0; i < bypassSendErrThreshold; i++ {
		g.OnSendResult(wan, testBypassBlockedErr, true)
	}
	if !g.IsSuppressed() {
		t.Fatal("expected guard to be suppressed")
	}

	// Spurious WSL/Hyper-V network change -> signature unchanged -> stays suppressed.
	if g.ResetIfRouteChanged(wslSig) {
		t.Fatal("unchanged routing signature must NOT reset bypass suppression")
	}
	if !g.IsSuppressed() {
		t.Fatal("guard must remain suppressed after WSL churn")
	}

	// Switching physical default NIC from WLAN to Ethernet -> signature changed -> resets suppression.
	ethSnap := routingSnapshot{
		v4: []routeEntry{
			{prefix: netip.MustParsePrefix("0.0.0.0/0"), iface: "sing-box", virtual: true, classified: true},
			{prefix: netip.MustParsePrefix("0.0.0.0/0"), iface: "以太网", virtual: false, classified: true},
		},
		defV4: []string{"以太网"},
	}
	ethSig := routingBypassFamilySignature(ethSnap, false)
	if !g.ResetIfRouteChanged(ethSig) {
		t.Fatal("physical default NIC change must reset bypass suppression")
	}
	if g.IsSuppressed() {
		t.Fatal("expected suppression to be cleared after physical default NIC change")
	}

	// Trip again, then turn off proxy TUN -> signature changed -> resets suppression.
	g.OnBindStateChanged(true)
	for i := 0; i < bypassSendErrThreshold; i++ {
		g.OnSendResult(wan, testBypassBlockedErr, true)
	}
	noTUNSnap := routingSnapshot{
		v4: []routeEntry{
			{prefix: netip.MustParsePrefix("0.0.0.0/0"), iface: "以太网", virtual: false, classified: true},
		},
		defV4: []string{"以太网"},
	}
	if !g.ResetIfRouteChanged(routingBypassFamilySignature(noTUNSnap, false)) {
		t.Fatal("proxy TUN removal must reset bypass suppression")
	}
	if g.IsSuppressed() {
		t.Fatal("expected suppression to be cleared after proxy TUN removal")
	}
}
