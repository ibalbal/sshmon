//go:build windows

package netd

import (
	"encoding/binary"
	"math/bits"
	"net"
	"net/netip"
	"sort"
	"strings"
	"syscall"
	"unsafe"

	"golang.org/x/sys/windows"
)

const (
	// Winsock2 socket options for per-socket physical interface binding on Windows.
	// IP_UNICAST_IF takes the interface index in network byte order (big-endian DWORD);
	// IPV6_UNICAST_IF takes the interface index in host byte order (DWORD).
	winIPUnicastIF   = 31
	winIPv6UnicastIF = 31
)

var (
	tunModIphlpapi            = windows.NewLazySystemDLL("iphlpapi.dll")
	tunProcGetIpForwardTable2 = tunModIphlpapi.NewProc("GetIpForwardTable2")
	tunProcFreeMibTable       = tunModIphlpapi.NewProc("FreeMibTable")
)

// Exact binary layout of Windows MIB_IPFORWARD_ROW2 (104 bytes on x64/arm64/x86).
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

func htonl32(v uint32) uint32 {
	// Windows runs little-endian on x86/x64/arm64; IP_UNICAST_IF requires network byte order.
	return bits.ReverseBytes32(v)
}

func supportsPhysicalInterfaceBind() bool {
	return true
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

type winMetricRoute struct {
	entry  routeEntry
	metric uint32
}

// readRoutingSnapshot reads the Windows IPv4 + IPv6 kernel routing tables in-process via
// iphlpapi!GetIpForwardTable2 (zero subprocesses, locale-independent) and maps interface
// indices to exact net.Interface names.
func readRoutingSnapshot() routingSnapshot {
	ifaces, err := net.Interfaces()
	if err != nil {
		return routingSnapshot{}
	}
	nameByIdx := make(map[uint32]string, len(ifaces))
	for _, iface := range ifaces {
		if iface.Flags&net.FlagUp != 0 {
			nameByIdx[uint32(iface.Index)] = iface.Name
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
		ifaceName := nameByIdx[row.InterfaceIndex]
		if ifaceName == "" {
			continue
		}
		destIP, ok := parseWinSockaddrInet(row.DestinationPrefix)
		if !ok {
			continue
		}
		bitsLen := int(row.DestinationPrefixLen)
		if destIP.Is4() {
			if bitsLen < 0 || bitsLen > 32 {
				continue
			}
			pfx := netip.PrefixFrom(destIP, bitsLen).Masked()
			v4Routes = append(v4Routes, winMetricRoute{
				entry:  routeEntry{prefix: pfx, iface: ifaceName},
				metric: row.Metric,
			})
		} else if destIP.Is6() {
			if bitsLen < 0 || bitsLen > 128 {
				continue
			}
			pfx := netip.PrefixFrom(destIP, bitsLen).Masked()
			v6Routes = append(v6Routes, winMetricRoute{
				entry:  routeEntry{prefix: pfx, iface: ifaceName},
				metric: row.Metric,
			})
		}
	}

	sort.SliceStable(v4Routes, func(i, j int) bool { return v4Routes[i].metric < v4Routes[j].metric })
	sort.SliceStable(v6Routes, func(i, j int) bool { return v6Routes[i].metric < v6Routes[j].metric })

	snap := routingSnapshot{
		v4: make([]routeEntry, 0, len(v4Routes)),
		v6: make([]routeEntry, 0, len(v6Routes)),
	}
	seenDefV4 := make(map[string]bool)
	for _, r := range v4Routes {
		snap.v4 = append(snap.v4, r.entry)
		if r.entry.prefix.Bits() == 0 && !isVirtualInterfaceName(r.entry.iface) && !seenDefV4[r.entry.iface] {
			seenDefV4[r.entry.iface] = true
			snap.defV4 = append(snap.defV4, r.entry.iface)
		}
	}
	seenDefV6 := make(map[string]bool)
	for _, r := range v6Routes {
		snap.v6 = append(snap.v6, r.entry)
		if r.entry.prefix.Bits() == 0 && !isVirtualInterfaceName(r.entry.iface) && !seenDefV6[r.entry.iface] {
			seenDefV6[r.entry.iface] = true
			snap.defV6 = append(snap.defV6, r.entry.iface)
		}
	}
	return snap
}

// discoverLocalNonFakeDNSServers reads active physical adapters' DNS servers via GetAdaptersAddresses
// and filters out loopback, link-local, and Fake-IP (198.18.0.0/15) addresses.
func discoverLocalNonFakeDNSServers() []string {
	size := uint32(32 * 1024)
	var buf []byte
	for attempt := 0; attempt < 3; attempt++ {
		buf = make([]byte, size)
		err := windows.GetAdaptersAddresses(
			windows.AF_UNSPEC,
			windows.GAA_FLAG_INCLUDE_PREFIX,
			0,
			(*windows.IpAdapterAddresses)(unsafe.Pointer(&buf[0])),
			&size,
		)
		if err == nil {
			break
		}
		if err != windows.ERROR_BUFFER_OVERFLOW {
			return nil
		}
	}
	if len(buf) == 0 {
		return nil
	}

	seen := make(map[string]bool)
	var out []string
	for aa := (*windows.IpAdapterAddresses)(unsafe.Pointer(&buf[0])); aa != nil; aa = aa.Next {
		if aa.OperStatus != windows.IfOperStatusUp {
			continue
		}
		friendly := windows.UTF16PtrToString(aa.FriendlyName)
		desc := windows.UTF16PtrToString(aa.Description)
		if isVirtualInterfaceName(friendly) || isVirtualInterfaceName(desc) {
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
			// Skip Windows IPv6 site-local fec0:0:0:ffff::1..3 dummy DNS entries.
			if ip.Is6() && strings.HasPrefix(strings.ToLower(ip.String()), "fec0:") {
				continue
			}
			hp := net.JoinHostPort(ip.String(), "53")
			if !seen[hp] {
				seen[hp] = true
				out = append(out, hp)
			}
		}
	}
	return out
}
