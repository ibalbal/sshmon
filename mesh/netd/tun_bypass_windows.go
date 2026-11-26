//go:build windows

package netd

import (
	"encoding/binary"
	"errors"
	"math/bits"
	"net"
	"net/netip"
	"sort"
	"strings"
	"sync"
	"syscall"
	"time"
	"unsafe"

	"golang.org/x/sys/windows"
)

const (
	// Winsock2 socket options for per-socket physical interface binding on Windows.
	// IP_UNICAST_IF takes the interface index in network byte order (big-endian DWORD);
	// IPV6_UNICAST_IF takes the interface index in host byte order (DWORD).
	winIPUnicastIF   = 31
	winIPv6UnicastIF = 31

	// Standard IANA interface types used to distinguish physical NICs from virtual/TUN adapters.
	winIfTypeEthernetCsmacd = 6  // IF_TYPE_ETHERNET_CSMACD
	winIfTypeIEEE80211      = 71 // IF_TYPE_IEEE80211
)

var (
	tunModIphlpapi            = windows.NewLazySystemDLL("iphlpapi.dll")
	tunProcGetIpForwardTable2 = tunModIphlpapi.NewProc("GetIpForwardTable2")
	tunProcGetBestRoute2      = tunModIphlpapi.NewProc("GetBestRoute2")
	tunProcFreeMibTable       = tunModIphlpapi.NewProc("FreeMibTable")

	// Hardware/driver Description signatures for virtual adapters that masquerade as
	// IF_TYPE_ETHERNET_CSMACD (e.g. OpenVPN TAP, Hyper-V vEthernet, VMware, VirtualBox).
	// Driver Description cannot be renamed by end users unlike FriendlyName.
	winVirtualDescSubstrings = []string{
		"wintun",
		"tap-windows",
		"openvpn",
		"hyper-v",
		"vmware",
		"virtualbox",
		"vbox",
		"virtual",
		"wireguard",
		"tailscale",
		"zerotier",
		"loopback",
		"npcap",
		"wan miniport",
		"bluetooth",
		"pseudo-interface",
		"km-test",
		"clash",
		"mihomo",
		"flclash",
		"sing-box",
		"singbox",
		"nekoray",
		"nekobox",
		"hiddify",
		"v2ray",
	}

	winAdapterCacheMu      sync.Mutex
	winAdapterCache        winAdapterSnapshot
	winAdapterCacheExpires time.Time
)

// Exact binary layout of Windows MIB_IPFORWARD_ROW2 (104 bytes on x86/x64/arm64).
type mibIPForwardRow2 struct {
	InterfaceLuid        uint64
	InterfaceIndex       uint32
	DestinationPrefix    [28]byte // SOCKADDR_INET
	DestinationPrefixLen uint8
	_pad1                [3]byte
	NextHop              [28]byte // SOCKADDR_INET
	SitePrefixLength     uint8
	_pad2                [3]byte
	ValidLifetime        uint32
	PreferredLifetime    uint32
	Metric               uint32
	Protocol             uint32
	Loopback             uint8
	AutoconfigureAddress uint8
	Publish              uint8
	Immortal             uint8
	Age                  uint32
	Origin               uint32
}

type mibIPForwardTable2Header struct {
	NumEntries uint32
	_pad       uint32
}

type winAdapterInfo struct {
	Index       uint32
	Friendly    string
	Description string
	IfType      uint32
	TunnelType  uint32
	IPv4Metric  uint32
	IPv6Metric  uint32
	Virtual     bool
}

type winAdapterSnapshot struct {
	byIndex    map[uint32]winAdapterInfo
	dnsServers []string
}

type winMetricRoute struct {
	entry           routeEntry
	effectiveMetric uint64 // uint64(routeMetric) + uint64(interfaceMetric)
}

func htonl32(v uint32) uint32 {
	// Windows runs little-endian on x86/x64/arm64; IP_UNICAST_IF requires network byte order.
	return bits.ReverseBytes32(v)
}

func supportsPhysicalInterfaceBind() bool {
	return true
}

func invalidatePlatformTUNCache() {
	winAdapterCacheMu.Lock()
	winAdapterCache = winAdapterSnapshot{}
	winAdapterCacheExpires = time.Time{}
	winAdapterCacheMu.Unlock()
}

func isSocketBypassBlockedError(err error) bool {
	return errors.Is(err, windows.WSAEACCES) ||
		errors.Is(err, windows.WSAENETUNREACH) ||
		errors.Is(err, windows.WSAEHOSTUNREACH)
}

func makeBindInterfaceControl(ifIndex int) func(network, address string, c syscall.RawConn) error {
	if ifIndex <= 0 {
		return nil
	}
	return func(network, _ string, c syscall.RawConn) error {
		var sockErr error
		if err := c.Control(func(fd uintptr) {
			if strings.HasSuffix(network, "6") {
				sockErr = windows.SetsockoptInt(windows.Handle(fd), windows.IPPROTO_IPV6, winIPv6UnicastIF, ifIndex)
			} else {
				sockErr = windows.SetsockoptInt(windows.Handle(fd), windows.IPPROTO_IP, winIPUnicastIF, int(htonl32(uint32(ifIndex))))
			}
		}); err != nil {
			return err
		}
		// Never hard-fail dialing if the kernel rejects binding on a transient interface change.
		_ = sockErr
		return nil
	}
}

// setUDPConnBoundInterface pins an active UDP socket to ifIndex (>0) on Windows via IP_UNICAST_IF / IPV6_UNICAST_IF,
// or clears the binding (ifIndex == 0) to restore standard OS routing.
func setUDPConnBoundInterface(conn *net.UDPConn, isV6 bool, ifIndex int) {
	if conn == nil {
		return
	}
	if ifIndex < 0 {
		ifIndex = 0
	}
	rawConn, err := conn.SyscallConn()
	if err != nil {
		return
	}
	_ = rawConn.Control(func(fd uintptr) {
		if isV6 {
			_ = windows.SetsockoptInt(windows.Handle(fd), windows.IPPROTO_IPV6, winIPv6UnicastIF, ifIndex)
		} else {
			_ = windows.SetsockoptInt(windows.Handle(fd), windows.IPPROTO_IP, winIPUnicastIF, int(htonl32(uint32(ifIndex))))
		}
	})
}

// classifyWindowsAdapterVirtual classifies a Windows adapter as virtual/TUN using kernel IfType,
// TunnelType, immutable driver Description, and FriendlyName fallback.
// Physical adapters are Ethernet (6) or IEEE 802.11 Wi-Fi (71) with TunnelType == 0 and a
// non-virtual driver Description.
func classifyWindowsAdapterVirtual(ifType, tunnelType uint32, friendly, description string) bool {
	if tunnelType != 0 {
		return true
	}
	if ifType != winIfTypeEthernetCsmacd && ifType != winIfTypeIEEE80211 {
		return true
	}
	descLower := strings.ToLower(strings.TrimSpace(description))
	for _, sub := range winVirtualDescSubstrings {
		if strings.Contains(descLower, sub) {
			return true
		}
	}
	return isVirtualInterfaceName(friendly)
}

func getWindowsAdapterSnapshotCached() winAdapterSnapshot {
	now := time.Now()
	winAdapterCacheMu.Lock()
	if len(winAdapterCache.byIndex) > 0 && now.Before(winAdapterCacheExpires) {
		snap := winAdapterCache
		winAdapterCacheMu.Unlock()
		return snap
	}
	winAdapterCacheMu.Unlock()

	snap := readWindowsAdapterSnapshot()

	winAdapterCacheMu.Lock()
	winAdapterCache = snap
	winAdapterCacheExpires = time.Now().Add(4 * time.Second)
	winAdapterCacheMu.Unlock()
	return snap
}

func readWindowsAdapterSnapshot() winAdapterSnapshot {
	size := uint32(64 * 1024)
	var buf []byte
	ok := false
	for attempt := 0; attempt < 4; attempt++ {
		if size == 0 {
			size = 64 * 1024
		}
		buf = make([]byte, size)
		err := windows.GetAdaptersAddresses(
			windows.AF_UNSPEC,
			windows.GAA_FLAG_INCLUDE_PREFIX,
			0,
			(*windows.IpAdapterAddresses)(unsafe.Pointer(&buf[0])),
			&size,
		)
		if err == nil {
			ok = true
			break
		}
		if err != windows.ERROR_BUFFER_OVERFLOW {
			return winAdapterSnapshot{}
		}
	}
	if !ok || len(buf) == 0 {
		return winAdapterSnapshot{}
	}

	byIndex := make(map[uint32]winAdapterInfo, 16)
	seenDNS := make(map[string]bool)
	var dnsServers []string

	for aa := (*windows.IpAdapterAddresses)(unsafe.Pointer(&buf[0])); aa != nil; aa = aa.Next {
		if aa.OperStatus != windows.IfOperStatusUp {
			continue
		}
		friendly := strings.TrimSpace(windows.UTF16PtrToString(aa.FriendlyName))
		desc := strings.TrimSpace(windows.UTF16PtrToString(aa.Description))
		isVirt := classifyWindowsAdapterVirtual(aa.IfType, aa.TunnelType, friendly, desc)

		info := winAdapterInfo{
			Index:       aa.IfIndex,
			Friendly:    friendly,
			Description: desc,
			IfType:      aa.IfType,
			TunnelType:  aa.TunnelType,
			IPv4Metric:  aa.Ipv4Metric,
			IPv6Metric:  aa.Ipv6Metric,
			Virtual:     isVirt,
		}
		if aa.IfIndex != 0 {
			byIndex[aa.IfIndex] = info
		}
		if aa.Ipv6IfIndex != 0 && aa.Ipv6IfIndex != aa.IfIndex {
			infoV6 := info
			infoV6.Index = aa.Ipv6IfIndex
			byIndex[aa.Ipv6IfIndex] = infoV6
		}

		if isVirt {
			continue
		}
		for dns := aa.FirstDnsServerAddress; dns != nil; dns = dns.Next {
			sa, err := dns.Address.Sockaddr.Sockaddr()
			if err != nil {
				continue
			}
			var ip netip.Addr
			switch v := sa.(type) {
			case *syscall.SockaddrInet4:
				ip = netip.AddrFrom4(v.Addr)
			case *syscall.SockaddrInet6:
				ip = netip.AddrFrom16(v.Addr)
			default:
				continue
			}
			ip = ip.Unmap()
			if !ip.IsValid() || ip.IsLoopback() || ip.IsUnspecified() || ip.IsLinkLocalUnicast() || isFakeIP(ip) {
				continue
			}
			// Skip Windows IPv6 site-local fec0:0:0:ffff::1..3 placeholder DNS entries.
			if ip.Is6() && strings.HasPrefix(strings.ToLower(ip.String()), "fec0:") {
				continue
			}
			hp := net.JoinHostPort(ip.String(), "53")
			if !seenDNS[hp] {
				seenDNS[hp] = true
				dnsServers = append(dnsServers, hp)
			}
		}
	}

	return winAdapterSnapshot{
		byIndex:    byIndex,
		dnsServers: dnsServers,
	}
}

func isPlatformVirtualInterface(iface net.Interface) bool {
	if iface.Index > 0 {
		adapters := getWindowsAdapterSnapshotCached()
		if info, ok := adapters.byIndex[uint32(iface.Index)]; ok {
			return info.Virtual
		}
	}
	return isVirtualInterfaceName(iface.Name)
}

func encodeWinSockaddrInet(ip netip.Addr) ([28]byte, bool) {
	var raw [28]byte
	u := ip.Unmap()
	if !u.IsValid() {
		return raw, false
	}
	if u.Is4() {
		binary.LittleEndian.PutUint16(raw[0:2], windows.AF_INET)
		ip4 := u.As4()
		copy(raw[4:8], ip4[:])
		return raw, true
	}
	if u.Is6() {
		binary.LittleEndian.PutUint16(raw[0:2], windows.AF_INET6)
		ip6 := u.As16()
		copy(raw[8:24], ip6[:])
		return raw, true
	}
	return raw, false
}

func parseWinSockaddrInet(raw [28]byte) (netip.Addr, bool) {
	family := binary.LittleEndian.Uint16(raw[0:2])
	switch family {
	case windows.AF_INET:
		var ip4 [4]byte
		copy(ip4[:], raw[4:8])
		return netip.AddrFrom4(ip4), true
	case windows.AF_INET6:
		var ip6 [16]byte
		copy(ip6[:], raw[8:24])
		return netip.AddrFrom16(ip6), true
	default:
		return netip.Addr{}, false
	}
}

// buildRoutingSnapshotFromWinRoutes sorts IPv4/IPv6 routes by effective metric
// (route metric + interface metric) so equal-length prefixes follow Windows' real tie-breaker
// and default physical interfaces (defV4/defV6) are ranked in actual OS preference order.
func buildRoutingSnapshotFromWinRoutes(v4Routes, v6Routes []winMetricRoute) routingSnapshot {
	sort.SliceStable(v4Routes, func(i, j int) bool { return v4Routes[i].effectiveMetric < v4Routes[j].effectiveMetric })
	sort.SliceStable(v6Routes, func(i, j int) bool { return v6Routes[i].effectiveMetric < v6Routes[j].effectiveMetric })

	snap := routingSnapshot{
		v4: make([]routeEntry, 0, len(v4Routes)),
		v6: make([]routeEntry, 0, len(v6Routes)),
	}
	seenDefV4 := make(map[string]bool)
	for _, r := range v4Routes {
		snap.v4 = append(snap.v4, r.entry)
		if r.entry.prefix.Bits() == 0 && !r.entry.isVirtual() && !seenDefV4[r.entry.iface] {
			seenDefV4[r.entry.iface] = true
			snap.defV4 = append(snap.defV4, r.entry.iface)
		}
	}
	seenDefV6 := make(map[string]bool)
	for _, r := range v6Routes {
		snap.v6 = append(snap.v6, r.entry)
		if r.entry.prefix.Bits() == 0 && !r.entry.isVirtual() && !seenDefV6[r.entry.iface] {
			seenDefV6[r.entry.iface] = true
			snap.defV6 = append(snap.defV6, r.entry.iface)
		}
	}
	return snap
}

func resolveWindowsRouteAdapter(ifIndex uint32, adapters winAdapterSnapshot, fallbackNames map[uint32]string) (name string, isVirtual bool, ok bool) {
	if info, found := adapters.byIndex[ifIndex]; found {
		n := info.Friendly
		if n == "" {
			n = fallbackNames[ifIndex]
		}
		if n == "" {
			n = info.Description
		}
		return n, info.Virtual, n != ""
	}
	if n := fallbackNames[ifIndex]; n != "" {
		return n, isVirtualInterfaceName(n), true
	}
	return "", false, false
}

// readRoutingSnapshot reads the Windows IPv4 + IPv6 kernel routing tables in-process via
// iphlpapi!GetIpForwardTable2 combined with adapter IfType/Description/InterfaceMetric from
// GetAdaptersAddresses (zero subprocesses, locale-independent).
func readRoutingSnapshot() routingSnapshot {
	adapters := getWindowsAdapterSnapshotCached()
	fallbackNames := make(map[uint32]string)
	if ifaces, err := net.Interfaces(); err == nil {
		for _, iface := range ifaces {
			if iface.Flags&net.FlagUp != 0 {
				fallbackNames[uint32(iface.Index)] = iface.Name
			}
		}
	}

	var tablePtr uintptr
	r1, _, _ := tunProcGetIpForwardTable2.Call(uintptr(windows.AF_UNSPEC), uintptr(unsafe.Pointer(&tablePtr)))
	if r1 != 0 || tablePtr == 0 {
		return routingSnapshot{}
	}
	defer tunProcFreeMibTable.Call(tablePtr)

	hdr := (*mibIPForwardTable2Header)(unsafe.Pointer(tablePtr))
	count := int(hdr.NumEntries)
	if count <= 0 || count > 65536 {
		return routingSnapshot{}
	}

	rowSize := unsafe.Sizeof(mibIPForwardRow2{})
	firstRow := tablePtr + unsafe.Sizeof(mibIPForwardTable2Header{})

	var v4Routes, v6Routes []winMetricRoute
	for i := 0; i < count; i++ {
		row := (*mibIPForwardRow2)(unsafe.Pointer(firstRow + uintptr(i)*rowSize))
		if row.Loopback != 0 {
			continue
		}
		ifaceName, isVirt, ok := resolveWindowsRouteAdapter(row.InterfaceIndex, adapters, fallbackNames)
		if !ok {
			continue
		}
		destIP, ok := parseWinSockaddrInet(row.DestinationPrefix)
		if !ok {
			continue
		}
		bitsLen := int(row.DestinationPrefixLen)
		adapterInfo := adapters.byIndex[row.InterfaceIndex]

		if destIP.Is4() {
			if bitsLen < 0 || bitsLen > 32 {
				continue
			}
			pfx := netip.PrefixFrom(destIP, bitsLen).Masked()
			effMetric := uint64(row.Metric) + uint64(adapterInfo.IPv4Metric)
			v4Routes = append(v4Routes, winMetricRoute{
				entry:           routeEntry{prefix: pfx, iface: ifaceName, virtual: isVirt},
				effectiveMetric: effMetric,
			})
		} else if destIP.Is6() {
			if bitsLen < 0 || bitsLen > 128 {
				continue
			}
			pfx := netip.PrefixFrom(destIP, bitsLen).Masked()
			effMetric := uint64(row.Metric) + uint64(adapterInfo.IPv6Metric)
			v6Routes = append(v6Routes, winMetricRoute{
				entry:           routeEntry{prefix: pfx, iface: ifaceName, virtual: isVirt},
				effectiveMetric: effMetric,
			})
		}
	}

	return buildRoutingSnapshotFromWinRoutes(v4Routes, v6Routes)
}

// lookupPlatformBestRoute asks the Windows kernel directly via iphlpapi!GetBestRoute2 which
// interface and prefix wins for ip (incorporating exact interface metrics and tie-breaking).
func lookupPlatformBestRoute(ip netip.Addr) (routeEntry, bool) {
	dst, ok := encodeWinSockaddrInet(ip)
	if !ok {
		return routeEntry{}, false
	}

	var bestRow mibIPForwardRow2
	var bestSrc [28]byte
	r1, _, _ := tunProcGetBestRoute2.Call(
		0,
		0,
		0,
		uintptr(unsafe.Pointer(&dst)),
		0,
		uintptr(unsafe.Pointer(&bestRow)),
		uintptr(unsafe.Pointer(&bestSrc)),
	)
	if r1 != 0 || bestRow.Loopback != 0 || bestRow.InterfaceIndex == 0 {
		return routeEntry{}, false
	}

	destIP, ok := parseWinSockaddrInet(bestRow.DestinationPrefix)
	if !ok {
		return routeEntry{}, false
	}
	maxBits := 32
	if destIP.Is6() {
		maxBits = 128
	}
	bitsLen := int(bestRow.DestinationPrefixLen)
	if bitsLen < 0 || bitsLen > maxBits {
		return routeEntry{}, false
	}

	adapters := getWindowsAdapterSnapshotCached()
	var ifaceName string
	var isVirt bool
	if info, found := adapters.byIndex[bestRow.InterfaceIndex]; found {
		ifaceName = info.Friendly
		isVirt = info.Virtual
	}
	if ifaceName == "" {
		if iface, err := net.InterfaceByIndex(int(bestRow.InterfaceIndex)); err == nil {
			ifaceName = iface.Name
			if !isVirt {
				isVirt = isVirtualInterfaceName(iface.Name)
			}
		}
	}
	if ifaceName == "" {
		return routeEntry{}, false
	}

	return routeEntry{
		prefix:  netip.PrefixFrom(destIP, bitsLen).Masked(),
		iface:   ifaceName,
		virtual: isVirt,
	}, true
}

// discoverLocalNonFakeDNSServers returns non-loopback, non-Fake-IP DNS servers from active
// physical Windows adapters (cached alongside the adapter snapshot).
func discoverLocalNonFakeDNSServers() []string {
	snap := getWindowsAdapterSnapshotCached()
	if len(snap.dnsServers) == 0 {
		return nil
	}
	return append([]string(nil), snap.dnsServers...)
}
