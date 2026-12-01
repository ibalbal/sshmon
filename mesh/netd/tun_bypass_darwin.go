//go:build darwin && !ios

package netd

import (
	"bufio"
	"context"
	"encoding/binary"
	"errors"
	"net"
	"net/netip"
	"os"
	"os/exec"
	"strings"
	"sync/atomic"
	"syscall"
	"time"

	"golang.org/x/net/route"
)

const (
	darwinIPBoundIF   = 25  // IP_BOUND_IF from <netinet/in.h>
	darwinIPv6BoundIF = 125 // IPV6_BOUND_IF from <netinet6/in6.h>

	// BSD PF_ROUTE constants from macOS <sys/socket.h> and <net/route.h>.
	darwinNetRTDump2  = 7          // NET_RT_DUMP2 (includes interface-scoped RTF_IFSCOPE routes)
	darwinRTMVersion  = 5          // RTM_VERSION
	darwinRTMGet      = 0x4        // RTM_GET
	darwinRTMGet2     = 0x14       // RTM_GET2
	darwinRtMsghdrLen = 0x5c       // sizeof(struct rt_msghdr) == sizeof(struct rt_msghdr2) on Darwin
	darwinRTFUp       = 0x1        // RTF_UP
	darwinRTFHost     = 0x4        // RTF_HOST
	darwinRTFReject   = 0x8        // RTF_REJECT
	darwinRTFBlackhol = 0x1000     // RTF_BLACKHOLE
	darwinRTFCloned   = 0x20000    // RTF_WASCLONED
	darwinRTFIfScope  = 0x1000000  // RTF_IFSCOPE
	darwinRTFCondemnd = 0x2000000  // RTF_CONDEMNED
	darwinRTFDead     = 0x20000000 // RTF_DEAD

	darwinRTAXDst     = 0
	darwinRTAXGateway = 1
	darwinRTAXNetmask = 2
	darwinRTAXIfp     = 4
	darwinRTAXMax     = 8
)

var (
	darwinBindRejected   atomic.Bool
	darwinSandboxCheckFn func() bool // optional unit-test override
)

func isMacAppSandbox() bool {
	if fn := darwinSandboxCheckFn; fn != nil {
		return fn()
	}
	if IsInProcessSandboxMode() {
		return true
	}
	return strings.TrimSpace(os.Getenv("APP_SANDBOX_CONTAINER_ID")) != ""
}

// supportsPhysicalInterfaceBind enables per-socket IP_BOUND_IF / IPV6_BOUND_IF on both Direct
// and MAS App Sandbox macOS builds, falling back dynamically via darwinBindRejected only if the
// kernel/sandbox actually rejects setsockopt with EPERM/EACCES.
func supportsPhysicalInterfaceBind() bool {
	return !darwinBindRejected.Load()
}

func makeBindInterfaceControl(ifIndex int) func(network, address string, c syscall.RawConn) error {
	if ifIndex <= 0 || darwinBindRejected.Load() {
		return nil
	}
	return func(network, _ string, c syscall.RawConn) error {
		var sockErr error
		if err := c.Control(func(fd uintptr) {
			if strings.HasSuffix(network, "6") {
				sockErr = syscall.SetsockoptInt(int(fd), syscall.IPPROTO_IPV6, darwinIPv6BoundIF, ifIndex)
			} else {
				sockErr = syscall.SetsockoptInt(int(fd), syscall.IPPROTO_IP, darwinIPBoundIF, ifIndex)
			}
		}); err != nil {
			if isSocketBypassBlockedError(err) {
				darwinBindRejected.Store(true)
			}
			// Never hard-fail dialing if App Sandbox or the kernel rejects raw socket control.
			return nil
		}
		if isSocketBypassBlockedError(sockErr) {
			darwinBindRejected.Store(true)
		}
		// Never hard-fail dialing if the kernel rejects binding on a transient interface change or sandbox restriction.
		return nil
	}
}

// setUDPConnBoundInterface binds an active UDP socket to ifIndex (>0) on macOS via IP_BOUND_IF / IPV6_BOUND_IF,
// or clears the binding (ifIndex == 0 -> IFSCOPE_NONE) to restore standard OS routing.
func setUDPConnBoundInterface(conn *net.UDPConn, isV6 bool, ifIndex int) {
	if conn == nil {
		return
	}
	if ifIndex < 0 {
		ifIndex = 0
	}
	if ifIndex > 0 && darwinBindRejected.Load() {
		return
	}
	rawConn, err := conn.SyscallConn()
	if err != nil {
		return
	}
	var sockErr error
	_ = rawConn.Control(func(fd uintptr) {
		if isV6 {
			sockErr = syscall.SetsockoptInt(int(fd), syscall.IPPROTO_IPV6, darwinIPv6BoundIF, ifIndex)
		} else {
			sockErr = syscall.SetsockoptInt(int(fd), syscall.IPPROTO_IP, darwinIPBoundIF, ifIndex)
		}
	})
	if ifIndex > 0 && isSocketBypassBlockedError(sockErr) {
		darwinBindRejected.Store(true)
	}
}

func darwinRoundup4(n int) int {
	if n <= 0 {
		return 4
	}
	return (n + 3) &^ 3
}

type darwinSockaddrSlice struct {
	raw   []byte
	saLen int
}

func parseDarwinSockaddrIP(sa darwinSockaddrSlice) (netip.Addr, bool) {
	if sa.saLen < 2 || len(sa.raw) < 2 {
		return netip.Addr{}, false
	}
	switch sa.raw[1] {
	case syscall.AF_INET:
		if sa.saLen < 8 || len(sa.raw) < 8 {
			return netip.Addr{}, false
		}
		return netip.AddrFrom4([4]byte{sa.raw[4], sa.raw[5], sa.raw[6], sa.raw[7]}), true
	case syscall.AF_INET6:
		if sa.saLen < 24 || len(sa.raw) < 24 {
			return netip.Addr{}, false
		}
		var ip16 [16]byte
		copy(ip16[:], sa.raw[8:24])
		// Clear KAME-embedded kernel scope ID in bytes [2:4] for link-local and interface/link-local multicast.
		if (ip16[0] == 0xfe && ip16[1]&0xc0 == 0x80) ||
			(ip16[0] == 0xff && (ip16[1]&0x0f == 0x01 || ip16[1]&0x0f == 0x02)) {
			ip16[2], ip16[3] = 0, 0
		}
		return netip.AddrFrom16(ip16), true
	default:
		return netip.Addr{}, false
	}
}

func parseDarwinLinkName(sa darwinSockaddrSlice, ifNames map[int]string) string {
	if sa.saLen < 8 || len(sa.raw) < 8 || sa.raw[1] != syscall.AF_LINK {
		return ""
	}
	nlen := int(sa.raw[5])
	if nlen > 0 && nlen != 0xff && 8+nlen <= sa.saLen && 8+nlen <= len(sa.raw) {
		return string(sa.raw[8 : 8+nlen])
	}
	if idx := int(binary.NativeEndian.Uint16(sa.raw[2:4])); idx > 0 && ifNames != nil {
		return ifNames[idx]
	}
	return ""
}

// parseDarwinCompressedNetmask decodes BSD kernel-compressed RTAX_NETMASK sockaddrs cleanly
// (handling sa_len == 0 for /0 as well as truncated trailing zero bytes for /1../32 and /1../128).
func parseDarwinCompressedNetmask(sa darwinSockaddrSlice, isV6 bool) (int, bool) {
	if sa.saLen == 0 {
		return 0, true
	}
	if isV6 {
		var mask [16]byte
		for i := 0; i < 16; i++ {
			off := 8 + i
			if off < sa.saLen && off < len(sa.raw) {
				mask[i] = sa.raw[off]
			}
		}
		ones, bits := net.IPMask(mask[:]).Size()
		if bits != 128 {
			return 0, false
		}
		return ones, true
	}
	var mask [4]byte
	for i := 0; i < 4; i++ {
		off := 4 + i
		if off < sa.saLen && off < len(sa.raw) {
			mask[i] = sa.raw[off]
		}
	}
	ones, bits := net.IPMask(mask[:]).Size()
	if bits != 32 {
		return 0, false
	}
	return ones, true
}

// parseDarwinRouteRIB parses a raw macOS PF_ROUTE sysctl RIB buffer (NET_RT_DUMP2 / NET_RT_DUMP)
// into a routingSnapshot plus the preferred physical IPv4 default gateway address.
func parseDarwinRouteRIB(rib []byte, ifNames map[int]string) (routingSnapshot, netip.Addr) {
	var (
		snap           routingSnapshot
		unscopedDefV4  []string
		scopedDefV4    []string
		unscopedDefV6  []string
		scopedDefV6    []string
		unscopedGWV4   netip.Addr
		scopedGWV4     netip.Addr
		seenUnscopedV4 = make(map[string]bool)
		seenScopedV4   = make(map[string]bool)
		seenUnscopedV6 = make(map[string]bool)
		seenScopedV6   = make(map[string]bool)
	)

	for len(rib) >= 4 {
		msglen := int(binary.NativeEndian.Uint16(rib[0:2]))
		if msglen < 4 || msglen > len(rib) {
			break
		}
		msg := rib[:msglen]
		rib = rib[msglen:]

		if len(msg) < darwinRtMsghdrLen || msg[2] != darwinRTMVersion {
			continue
		}
		msgType := msg[3]
		if msgType != darwinRTMGet && msgType != darwinRTMGet2 {
			continue
		}

		flags := int(binary.NativeEndian.Uint32(msg[8:12]))
		if flags&darwinRTFUp == 0 {
			continue
		}
		if flags&(darwinRTFCloned|darwinRTFReject|darwinRTFBlackhol|darwinRTFDead|darwinRTFCondemnd) != 0 {
			continue
		}

		ifIndex := int(binary.NativeEndian.Uint16(msg[4:6]))
		addrsMask := binary.NativeEndian.Uint32(msg[12:16])
		isScoped := flags&darwinRTFIfScope != 0
		isHost := flags&darwinRTFHost != 0

		var addrs [darwinRTAXMax]darwinSockaddrSlice
		var present [darwinRTAXMax]bool
		body := msg[darwinRtMsghdrLen:]
		for i := uint(0); i < darwinRTAXMax && len(body) > 0; i++ {
			if addrsMask&(1<<i) == 0 {
				continue
			}
			saLen := int(body[0])
			if saLen > len(body) {
				break
			}
			step := darwinRoundup4(saLen)
			end := step
			if end > len(body) {
				end = len(body)
			}
			addrs[i] = darwinSockaddrSlice{raw: body[:end], saLen: saLen}
			present[i] = true
			if step >= len(body) {
				body = nil
			} else {
				body = body[step:]
			}
		}

		if !present[darwinRTAXDst] {
			continue
		}
		dst, ok := parseDarwinSockaddrIP(addrs[darwinRTAXDst])
		if !ok {
			continue
		}
		isV6 := dst.Is6()

		var bits int
		if present[darwinRTAXNetmask] {
			var maskOK bool
			bits, maskOK = parseDarwinCompressedNetmask(addrs[darwinRTAXNetmask], isV6)
			if !maskOK {
				continue
			}
		} else if isHost {
			if isV6 {
				bits = 128
			} else {
				bits = 32
			}
		} else if dst.IsUnspecified() {
			bits = 0
		} else if isV6 {
			bits = 128
		} else {
			bits = 32
		}

		ifaceName := ""
		if ifNames != nil && ifIndex > 0 {
			ifaceName = ifNames[ifIndex]
		}
		if ifaceName == "" && present[darwinRTAXIfp] {
			ifaceName = parseDarwinLinkName(addrs[darwinRTAXIfp], ifNames)
		}
		if ifaceName == "" && present[darwinRTAXGateway] {
			ifaceName = parseDarwinLinkName(addrs[darwinRTAXGateway], ifNames)
		}
		if ifaceName == "" {
			continue
		}

		pfx := netip.PrefixFrom(dst, bits).Masked()
		isVirt := isVirtualInterfaceName(ifaceName)

		if bits == 0 && !isVirt {
			if isV6 {
				if isScoped {
					if !seenScopedV6[ifaceName] {
						seenScopedV6[ifaceName] = true
						scopedDefV6 = append(scopedDefV6, ifaceName)
					}
				} else {
					if !seenUnscopedV6[ifaceName] {
						seenUnscopedV6[ifaceName] = true
						unscopedDefV6 = append(unscopedDefV6, ifaceName)
					}
				}
			} else {
				if isScoped {
					if !seenScopedV4[ifaceName] {
						seenScopedV4[ifaceName] = true
						scopedDefV4 = append(scopedDefV4, ifaceName)
					}
				} else {
					if !seenUnscopedV4[ifaceName] {
						seenUnscopedV4[ifaceName] = true
						unscopedDefV4 = append(unscopedDefV4, ifaceName)
					}
				}
				if present[darwinRTAXGateway] {
					if gw, gwOK := parseDarwinSockaddrIP(addrs[darwinRTAXGateway]); gwOK && gw.Is4() && !gw.IsUnspecified() && !gw.IsLoopback() {
						if !isScoped && !unscopedGWV4.IsValid() {
							unscopedGWV4 = gw
						} else if isScoped && !scopedGWV4.IsValid() {
							scopedGWV4 = gw
						}
					}
				}
			}
		}

		// Unscoped routing entries mirror kernel longest-prefix selection for ordinary unbound sockets.
		if !isScoped {
			entry := routeEntry{
				prefix:  pfx,
				iface:   ifaceName,
				virtual: isVirt,
			}
			if isV6 {
				snap.v6 = append(snap.v6, entry)
			} else {
				snap.v4 = append(snap.v4, entry)
			}
		}
	}

	// Unscoped physical defaults rank ahead of interface-scoped (RTF_IFSCOPE) physical defaults.
	appendUnique := func(base, extra []string) []string {
		out := append([]string(nil), base...)
		seen := make(map[string]bool, len(out))
		for _, s := range out {
			seen[s] = true
		}
		for _, s := range extra {
			if !seen[s] {
				seen[s] = true
				out = append(out, s)
			}
		}
		return out
	}
	snap.defV4 = appendUnique(unscopedDefV4, scopedDefV4)
	snap.defV6 = appendUnique(unscopedDefV6, scopedDefV6)

	gw := unscopedGWV4
	if !gw.IsValid() {
		gw = scopedGWV4
	}
	return snap, gw
}

func readDarwinRoutingAndGatewaySysctl() (routingSnapshot, netip.Addr) {
	ifNames := make(map[int]string)
	if ifaces, err := net.Interfaces(); err == nil {
		for _, iface := range ifaces {
			ifNames[iface.Index] = iface.Name
		}
	}

	rib, err := route.FetchRIB(syscall.AF_UNSPEC, route.RIBType(darwinNetRTDump2), 0)
	if err != nil || len(rib) == 0 {
		rib, err = route.FetchRIB(syscall.AF_UNSPEC, route.RIBTypeRoute, 0)
		if err != nil || len(rib) == 0 {
			return routingSnapshot{}, netip.Addr{}
		}
	}
	return parseDarwinRouteRIB(rib, ifNames)
}

// readRoutingSnapshot reads macOS IPv4 + IPv6 kernel routing tables in-process via BSD PF_ROUTE
// sysctl (NET_RT_DUMP2), spawning ZERO netstat subprocesses and working cleanly inside MAS App Sandbox.
func readRoutingSnapshot() routingSnapshot {
	snap, _ := readDarwinRoutingAndGatewaySysctl()
	return snap
}

// discoverDarwinSysctlDefaultGatewayIPv4 returns the active physical IPv4 default gateway via
// in-process BSD sysctl (zero `/sbin/route` subprocesses, MAS App Sandbox compatible).
func discoverDarwinSysctlDefaultGatewayIPv4() netip.Addr {
	_, gw := readDarwinRoutingAndGatewaySysctl()
	return gw
}

func discoverLocalNonFakeDNSServers() []string {
	if isMacAppSandbox() {
		return parseResolvConfRealDNSServers("/etc/resolv.conf")
	}
	ctx, cancel := context.WithTimeout(context.Background(), 400*time.Millisecond)
	defer cancel()
	out, err := exec.CommandContext(ctx, "/usr/sbin/scutil", "--dns").Output()
	if err != nil {
		return parseResolvConfRealDNSServers("/etc/resolv.conf")
	}
	return parseScutilRealDNSServers(string(out))
}

func parseResolvConfRealDNSServers(path string) []string {
	f, err := os.Open(path)
	if err != nil {
		return nil
	}
	defer f.Close()

	seen := make(map[string]bool)
	var out []string
	sc := bufio.NewScanner(f)
	for sc.Scan() {
		line := strings.TrimSpace(sc.Text())
		if !strings.HasPrefix(line, "nameserver") {
			continue
		}
		fields := strings.Fields(line)
		if len(fields) < 2 {
			continue
		}
		rawIP := fields[1]
		if pct := strings.Index(rawIP, "%"); pct > 0 {
			rawIP = rawIP[:pct]
		}
		ip, err := netip.ParseAddr(rawIP)
		if err != nil {
			continue
		}
		ip = ip.Unmap()
		if ip.IsLoopback() || ip.IsUnspecified() || ip.IsLinkLocalUnicast() || isFakeIP(ip) {
			continue
		}
		hp := net.JoinHostPort(ip.String(), "53")
		if !seen[hp] {
			seen[hp] = true
			out = append(out, hp)
		}
	}
	return out
}

func invalidatePlatformTUNCache() {
	darwinBindRejected.Store(false)
}

func isPlatformVirtualInterface(iface net.Interface) bool {
	return isVirtualInterfaceName(iface.Name)
}

func lookupPlatformBestRoute(_ netip.Addr) (routeEntry, bool) {
	return routeEntry{}, false
}

func isSocketBypassBlockedError(err error) bool {
	return errors.Is(err, syscall.EACCES) || errors.Is(err, syscall.EPERM)
}
