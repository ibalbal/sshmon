package netd

import (
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"net/netip"
	"sort"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"
)

var inProcessSandboxMode atomic.Bool

// SetInProcessSandboxMode enables App-Sandbox-safe networking (zero external routing/DNS subprocesses,
// graceful fallback to standard net.Dialer when IP_BOUND_IF or routing inspection is restricted).
func SetInProcessSandboxMode(enabled bool) {
	inProcessSandboxMode.Store(enabled)
}

// IsInProcessSandboxMode reports whether in-process App Sandbox mode has been activated.
func IsInProcessSandboxMode() bool {
	return inProcessSandboxMode.Load()
}

var (
	fakeIPPrefix = netip.MustParsePrefix("198.18.0.0/15")

	// Fast public DNS fallbacks used only via physical NIC when bypassing Fake-IP TUN proxies.
	bypassFallbackDNSServers = []string{
		"223.5.5.5:53",
		"119.29.29.29:53",
		"1.1.1.1:53",
		"8.8.8.8:53",
	}
)

const (
	bypassSendErrThreshold = 3
	bypassBlackholeWindow  = 25 * time.Second
	bypassMinProbesForHole = 6
	bypassSuppressDuration = 90 * time.Second
)

// udpBypassGuard monitors per-socket UDP interface binding health so that when a firewall
// (e.g. Windows WFP under sing-box/v2rayN/Hiddify strict_route, or macOS includeAllNetworks)
// rejects or silently blackholes outbound UDP pinned to a physical NIC, MagicSock automatically
// unbinds and falls back to normal OS routing instead of breaking P2P and UDP relay.
//
// Hot-path methods (OnSendResult on success, OnReceive) are 100% lock-free using atomics so
// interactive QUIC traffic never contends on a mutex.
type udpBypassGuard struct {
	now func() time.Time

	// Atomic hot-path state (read/updated on every UDP packet without acquiring mu).
	bound           atomic.Bool
	consecSendErrs  atomic.Int32
	probesSinceBind atomic.Int64
	rxSinceBind     atomic.Int64
	firstProbeAtNs  atomic.Int64 // unix nano of first authoritative probe since bind/reset (0 = none yet)

	// Cold-path circuit-breaker metadata protected by mu.
	mu              sync.Mutex
	boundSince      time.Time
	suppressedUntil time.Time
	suppressReason  string
	activeRouteSig  string
	suppressedSig   string
}

func (g *udpBypassGuard) nowTime() time.Time {
	if g.now != nil {
		return g.now()
	}
	return time.Now()
}

func (g *udpBypassGuard) IsSuppressed() bool {
	g.mu.Lock()
	defer g.mu.Unlock()
	return !g.suppressedUntil.IsZero() && g.nowTime().Before(g.suppressedUntil)
}

func (g *udpBypassGuard) SetActiveRouteSignature(sig string) {
	g.mu.Lock()
	g.activeRouteSig = sig
	g.mu.Unlock()
}

func (g *udpBypassGuard) resetCountersLocked() {
	g.consecSendErrs.Store(0)
	g.probesSinceBind.Store(0)
	g.rxSinceBind.Store(0)
	g.firstProbeAtNs.Store(0)
}

func (g *udpBypassGuard) Reset() {
	g.mu.Lock()
	g.suppressedUntil = time.Time{}
	g.suppressReason = ""
	g.suppressedSig = ""
	g.resetCountersLocked()
	if g.bound.Load() {
		g.boundSince = g.nowTime()
	}
	g.mu.Unlock()
}

// ResetIfRouteChanged clears an active suppression only when the key routing topology signature
// (physical default interface set + proxy TUN interface set) actually changed, avoiding repeated
// strict_route P2P drops on spurious virtual NIC churn (e.g. Hyper-V / WSL adapter events).
func (g *udpBypassGuard) ResetIfRouteChanged(newSig string) bool {
	g.mu.Lock()
	defer g.mu.Unlock()
	if g.suppressedUntil.IsZero() || !g.nowTime().Before(g.suppressedUntil) {
		g.activeRouteSig = newSig
		return false
	}
	if newSig == g.suppressedSig {
		return false
	}
	g.suppressedUntil = time.Time{}
	g.suppressReason = ""
	g.suppressedSig = ""
	g.resetCountersLocked()
	g.activeRouteSig = newSig
	if g.bound.Load() {
		g.boundSince = g.nowTime()
	}
	return true
}

func (g *udpBypassGuard) OnBindStateChanged(bound bool) {
	g.mu.Lock()
	if bound && !g.bound.Load() {
		g.boundSince = g.nowTime()
		g.resetCountersLocked()
		g.bound.Store(true)
	} else if !bound {
		g.bound.Store(false)
		g.consecSendErrs.Store(0)
		g.firstProbeAtNs.Store(0)
	}
	g.mu.Unlock()
}

func (g *udpBypassGuard) OnSendResult(dst *net.UDPAddr, err error, isProbe bool) (trip bool, reason string) {
	if dst == nil || dst.IP == nil || dst.IP.IsLoopback() {
		return false, ""
	}
	if !g.bound.Load() {
		return false, ""
	}
	if err == nil {
		if g.consecSendErrs.Load() != 0 {
			g.consecSendErrs.Store(0)
		}
		if isProbe {
			if g.firstProbeAtNs.Load() == 0 {
				g.firstProbeAtNs.CompareAndSwap(0, g.nowTime().UnixNano())
			}
			g.probesSinceBind.Add(1)
		}
		return false, ""
	}
	if !isSocketBypassBlockedError(err) {
		return false, ""
	}

	// Slow error path: serialize circuit-breaker transition under mu.
	g.mu.Lock()
	defer g.mu.Unlock()
	if !g.bound.Load() {
		return false, ""
	}
	if g.consecSendErrs.Add(1) >= bypassSendErrThreshold {
		g.bound.Store(false)
		g.consecSendErrs.Store(0)
		g.firstProbeAtNs.Store(0)
		g.suppressedUntil = g.nowTime().Add(bypassSuppressDuration)
		g.suppressedSig = g.activeRouteSig
		g.suppressReason = fmt.Sprintf("udp send blocked %d times (%v)", bypassSendErrThreshold, err)
		return true, g.suppressReason
	}
	return false, ""
}

func (g *udpBypassGuard) OnReceive(src *net.UDPAddr) {
	if src == nil || src.IP == nil || src.IP.IsLoopback() {
		return
	}
	if !g.bound.Load() {
		return
	}
	if g.consecSendErrs.Load() != 0 {
		g.consecSendErrs.Store(0)
	}
	if g.rxSinceBind.Load() == 0 {
		g.rxSinceBind.Store(1)
	}
}

func (g *udpBypassGuard) CheckBlackhole() (trip bool, reason string) {
	if !g.bound.Load() || g.rxSinceBind.Load() > 0 {
		return false, ""
	}
	probes := g.probesSinceBind.Load()
	if probes < bypassMinProbesForHole {
		return false, ""
	}
	firstProbeNs := g.firstProbeAtNs.Load()
	if firstProbeNs <= 0 {
		return false, ""
	}

	g.mu.Lock()
	defer g.mu.Unlock()
	if !g.bound.Load() || g.rxSinceBind.Load() > 0 {
		return false, ""
	}
	probes = g.probesSinceBind.Load()
	if probes < bypassMinProbesForHole {
		return false, ""
	}
	firstProbeNs = g.firstProbeAtNs.Load()
	if firstProbeNs <= 0 {
		return false, ""
	}
	now := g.nowTime()
	// Measure blackhole window from BOTH bind time and first authoritative probe time so an idle
	// bound socket that sends its first probe burst never trips milliseconds later before replies arrive!
	refTime := time.Unix(0, firstProbeNs)
	if !g.boundSince.IsZero() && g.boundSince.After(refTime) {
		refTime = g.boundSince
	}
	elapsed := now.Sub(refTime)
	if elapsed < bypassBlackholeWindow {
		return false, ""
	}
	g.bound.Store(false)
	g.firstProbeAtNs.Store(0)
	g.suppressedUntil = now.Add(bypassSuppressDuration)
	g.suppressedSig = g.activeRouteSig
	g.suppressReason = fmt.Sprintf("no external UDP responses after %d probes in %s (possible strict_route/firewall drop)", probes, elapsed.Round(time.Second))
	return true, g.suppressReason
}

// isFakeIP reports whether addr falls inside the RFC 2544 benchmark range (198.18.0.0/15)
// commonly used by Shadowrocket, Clash, Surge, and sing-box TUN Fake-IP resolvers.
func isFakeIP(addr netip.Addr) bool {
	if !addr.IsValid() {
		return false
	}
	u := addr.Unmap()
	return u.Is4() && fakeIPPrefix.Contains(u)
}

func isLoopbackHost(host string) bool {
	h := strings.ToLower(strings.Trim(strings.TrimSpace(host), "[]"))
	if h == "localhost" || strings.HasSuffix(h, ".localhost") {
		return true
	}
	if ip, err := netip.ParseAddr(h); err == nil {
		return ip.Unmap().IsLoopback()
	}
	return false
}

type physicalIfaceInfo struct {
	Index       int
	Name        string
	IPv4        []netip.Prefix
	IPv6        []netip.Prefix
	IsDefaultV4 bool
	IsDefaultV6 bool
	DefaultRank int
}

type cachedDNSRecord struct {
	addrs     []netip.Addr
	expiresAt time.Time
}

var (
	physIfaceMu      sync.Mutex
	physIfaceCache   []physicalIfaceInfo
	physIfaceExpires time.Time

	bypassDNSMu     sync.Mutex
	bypassDNSCache  = make(map[string]cachedDNSRecord)
	localDNSMu      sync.Mutex
	localDNSCache   []string
	localDNSExpires time.Time

	routeSnapMu      sync.Mutex
	routeSnap        routingSnapshot
	routeSnapExpires time.Time
)

// routeEntry is one non-scoped, non-cloned entry of the kernel routing table.
// When classified is true (e.g. Windows IfType + driver Description from GetAdaptersAddresses),
// virtual is authoritative so a user-named PPPoE adapter like "PPPoE" is never misclassified
// back to virtual by name heuristics. When classified is false (e.g. macOS netstat routes or
// unit-test fixtures), isVirtual() falls back to name-based matching.
type routeEntry struct {
	prefix     netip.Prefix
	iface      string
	virtual    bool
	classified bool
}

func (e routeEntry) isVirtual() bool {
	if e.classified {
		return e.virtual
	}
	return e.virtual || isVirtualInterfaceName(e.iface)
}

// isBroadUnicastPrefix reports whether p is a default or very broad unicast route (< /8)
// characteristic of a proxy-style TUN (0/0, 0/1, 128/1, 2/7, 64/2, ::/0, ::/1, ...).
// Multicast (224.0.0.0/4, ff00::/8), Class E reserved (240.0.0.0/4), link-local, and
// broadcast routes present on ordinary virtual NICs (WSL/Hyper-V/VMware/VPN) are excluded.
func isBroadUnicastPrefix(p netip.Prefix) bool {
	if !p.IsValid() || p.Bits() >= 8 {
		return false
	}
	addr := p.Addr().Unmap()
	if addr.IsMulticast() || addr.IsLinkLocalUnicast() || addr.IsLinkLocalMulticast() {
		return false
	}
	if addr.Is4() && addr.As4()[0] >= 224 {
		return false
	}
	return true
}

type routingSnapshot struct {
	v4, v6       []routeEntry
	defV4, defV6 []string
}

func (s routingSnapshot) hasPhysicalDefault(v6 bool) bool {
	if v6 {
		return len(s.defV6) > 0
	}
	return len(s.defV4) > 0
}

func (s routingSnapshot) entriesForFamily(v6 bool) []routeEntry {
	if v6 {
		return s.v6
	}
	return s.v4
}

// routingBypassFamilySignature computes a canonical fingerprint of the bypass-relevant topology
// for one address family: the sorted unique set of physical default-route interfaces plus the
// sorted unique set of virtual interfaces holding broad unicast (proxy-TUN) routes.
// Non-proxy virtual NIC churn (Hyper-V/WSL/VMware/Docker) leaves the signature unchanged.
func routingBypassFamilySignature(snap routingSnapshot, v6 bool) string {
	rawDef := snap.defV4
	if v6 {
		rawDef = snap.defV6
	}
	defSet := make(map[string]struct{}, len(rawDef))
	defs := make([]string, 0, len(rawDef))
	for _, name := range rawDef {
		if name == "" {
			continue
		}
		if _, ok := defSet[name]; !ok {
			defSet[name] = struct{}{}
			defs = append(defs, name)
		}
	}
	sort.Strings(defs)

	entries := snap.entriesForFamily(v6)
	tunSet := make(map[string]struct{})
	var tuns []string
	for _, e := range entries {
		if isBroadUnicastPrefix(e.prefix) && e.isVirtual() && e.iface != "" {
			if _, ok := tunSet[e.iface]; !ok {
				tunSet[e.iface] = struct{}{}
				tuns = append(tuns, e.iface)
			}
		}
	}
	sort.Strings(tuns)

	return "def=" + strings.Join(defs, ",") + "|tun=" + strings.Join(tuns, ",")
}

func getRoutingSnapshot() routingSnapshot {
	now := time.Now()
	routeSnapMu.Lock()
	if now.Before(routeSnapExpires) {
		snap := routeSnap
		routeSnapMu.Unlock()
		return snap
	}
	routeSnapMu.Unlock()

	snap := readRoutingSnapshot()
	routeSnapMu.Lock()
	routeSnap = snap
	routeSnapExpires = time.Now().Add(4 * time.Second)
	routeSnapMu.Unlock()
	return snap
}

// InvalidateTUNBypassCache clears cached physical interfaces and DNS records (e.g. on Wi-Fi/VPN changes).
func InvalidateTUNBypassCache() {
	physIfaceMu.Lock()
	physIfaceCache = nil
	physIfaceExpires = time.Time{}
	physIfaceMu.Unlock()

	bypassDNSMu.Lock()
	bypassDNSCache = make(map[string]cachedDNSRecord)
	bypassDNSMu.Unlock()

	localDNSMu.Lock()
	localDNSCache = nil
	localDNSExpires = time.Time{}
	localDNSMu.Unlock()

	routeSnapMu.Lock()
	routeSnap = routingSnapshot{}
	routeSnapExpires = time.Time{}
	routeSnapMu.Unlock()

	invalidatePlatformTUNCache()
}

func getPhysicalInterfacesCached() []physicalIfaceInfo {
	now := time.Now()
	physIfaceMu.Lock()
	if len(physIfaceCache) > 0 && now.Before(physIfaceExpires) {
		out := append([]physicalIfaceInfo(nil), physIfaceCache...)
		physIfaceMu.Unlock()
		return out
	}
	physIfaceMu.Unlock()

	discovered := discoverPhysicalInterfaces()

	physIfaceMu.Lock()
	physIfaceCache = discovered
	physIfaceExpires = time.Now().Add(4 * time.Second)
	physIfaceMu.Unlock()

	return append([]physicalIfaceInfo(nil), discovered...)
}

func discoverPhysicalInterfaces() []physicalIfaceInfo {
	ifaces, err := net.Interfaces()
	if err != nil {
		return nil
	}
	snap := getRoutingSnapshot()
	defV4, defV6 := snap.defV4, snap.defV6
	defV4Rank := make(map[string]int, len(defV4))
	for i, name := range defV4 {
		if _, exists := defV4Rank[name]; !exists {
			defV4Rank[name] = i
		}
	}
	defV6Rank := make(map[string]int, len(defV6))
	for i, name := range defV6 {
		if _, exists := defV6Rank[name]; !exists {
			defV6Rank[name] = i
		}
	}

	out := make([]physicalIfaceInfo, 0, len(ifaces))
	for _, iface := range ifaces {
		if iface.Flags&net.FlagUp == 0 || iface.Flags&net.FlagLoopback != 0 {
			continue
		}
		if isPlatformVirtualInterface(iface) {
			continue
		}
		addrs, err := iface.Addrs()
		if err != nil {
			continue
		}
		info := physicalIfaceInfo{
			Index:       iface.Index,
			Name:        iface.Name,
			DefaultRank: 1000,
		}
		for _, raw := range addrs {
			ipNet, ok := raw.(*net.IPNet)
			if !ok || ipNet.IP == nil {
				continue
			}
			addr, ok := netip.AddrFromSlice(ipNet.IP)
			if !ok {
				continue
			}
			addr = addr.Unmap()
			if !addr.IsValid() || addr.IsLoopback() || addr.IsUnspecified() || addr.IsMulticast() || addr.IsLinkLocalUnicast() || addr.IsLinkLocalMulticast() {
				continue
			}
			if isFakeIP(addr) {
				continue
			}
			ones, bits := ipNet.Mask.Size()
			if addr.Is4() && bits == 32 && ones > 0 {
				info.IPv4 = append(info.IPv4, netip.PrefixFrom(addr, ones))
			} else if addr.Is6() && bits == 128 && ones > 0 {
				info.IPv6 = append(info.IPv6, netip.PrefixFrom(addr, ones))
			}
		}
		if len(info.IPv4) == 0 && len(info.IPv6) == 0 {
			continue
		}
		if rank, ok := defV4Rank[iface.Name]; ok {
			info.IsDefaultV4 = true
			if rank < info.DefaultRank {
				info.DefaultRank = rank
			}
		}
		if rank, ok := defV6Rank[iface.Name]; ok {
			info.IsDefaultV6 = true
			if rank < info.DefaultRank {
				info.DefaultRank = rank
			}
		}
		out = append(out, info)
	}

	sort.SliceStable(out, func(i, j int) bool {
		if out[i].DefaultRank != out[j].DefaultRank {
			return out[i].DefaultRank < out[j].DefaultRank
		}
		// Prefer standard macOS primary physical interfaces (en0, en1, en*) over misc interfaces.
		iEn := strings.HasPrefix(out[i].Name, "en")
		jEn := strings.HasPrefix(out[j].Name, "en")
		if iEn != jEn {
			return iEn
		}
		return out[i].Index < out[j].Index
	})
	return out
}

// selectPhysicalInterfaceFromList chooses the best physical interface for targetIP:
// 1. Loopback / unspecified / link-local / Fake-IP -> (0, "") so these never bind to a physical NIC.
// 2. Direct subnet match (longest prefix wins) -> preserves dual-NIC LAN routing.
// 3. Primary default physical interface for target's address family.
// If no physical interface owns a default route for that family, return (0, "") instead of falling
// back to an arbitrary NIC (e.g. an unrouted Ethernet carrier under PPPoE).
func selectPhysicalInterfaceFromList(ifaces []physicalIfaceInfo, targetIP netip.Addr, wantV6 bool) (int, string) {
	if targetIP.IsValid() {
		u := targetIP.Unmap()
		if u.IsLoopback() || u.IsUnspecified() || u.IsLinkLocalUnicast() || isFakeIP(u) {
			return 0, ""
		}
		wantV6 = u.Is6()

		// Longest-prefix direct LAN subnet match first.
		bestIdx, bestName, bestBits := 0, "", -1
		for _, iface := range ifaces {
			prefixes := iface.IPv4
			if wantV6 {
				prefixes = iface.IPv6
			}
			for _, pfx := range prefixes {
				if pfx.Contains(u) && pfx.Bits() > bestBits {
					bestIdx = iface.Index
					bestName = iface.Name
					bestBits = pfx.Bits()
				}
			}
		}
		if bestIdx > 0 {
			return bestIdx, bestName
		}
	}

	// Primary default physical route interface for this family.
	for _, iface := range ifaces {
		if wantV6 {
			if iface.IsDefaultV6 && len(iface.IPv6) > 0 {
				return iface.Index, iface.Name
			}
		} else {
			if iface.IsDefaultV4 && len(iface.IPv4) > 0 {
				return iface.Index, iface.Name
			}
		}
	}
	return 0, ""
}

func selectPrimaryPhysicalInterface(wantV6 bool) (int, string) {
	return selectPhysicalInterfaceFromList(getPhysicalInterfacesCached(), netip.Addr{}, wantV6)
}

func selectPhysicalInterfaceForTarget(targetIP netip.Addr) (int, string) {
	if !targetIP.IsValid() {
		return selectPrimaryPhysicalInterface(false)
	}
	u := targetIP.Unmap()
	return selectPhysicalInterfaceFromList(getPhysicalInterfacesCached(), u, u.Is6())
}

// parseNetstatDefaultPhysicalInterfaces extracts non-virtual interface names carrying `default` routes
// from `netstat -rn -f inet` / `-f inet6` output on macOS/BSD.
func parseNetstatDefaultPhysicalInterfaces(output string) []string {
	seen := make(map[string]bool)
	var out []string
	for _, line := range strings.Split(output, "\n") {
		fields := strings.Fields(line)
		if len(fields) < 4 {
			continue
		}
		if fields[0] != "default" {
			continue
		}
		// macOS netstat -rn columns: Destination Gateway Flags [Refs Use] Netif [Expire]
		// Netif is typically fields[3] (older/compact) or the token matching an interface name.
		// Specifically on macOS Sonoma/Sequoia:
		// default 192.168.1.1 UGScIg en0
		// default link#21 UCSg utun4
		var ifaceName string
		for idx := 3; idx < len(fields); idx++ {
			tok := fields[idx]
			if tok == "" {
				continue
			}
			// Skip purely numeric counters (Refs/Use/Expire)
			allDigits := true
			for i := 0; i < len(tok); i++ {
				if tok[i] < '0' || tok[i] > '9' {
					allDigits = false
					break
				}
			}
			if allDigits {
				continue
			}
			ifaceName = tok
			break
		}
		if ifaceName == "" || isVirtualInterfaceName(ifaceName) {
			continue
		}
		if !seen[ifaceName] {
			seen[ifaceName] = true
			out = append(out, ifaceName)
		}
	}
	return out
}

// parseNetstatDestination converts a `netstat -rn` destination column into a prefix.
// netstat abbreviates IPv4 classfully: "10" = 10/8, "192.168.10" = /24, "128.0/1" = 128.0.0.0/1.
func parseNetstatDestination(dest string, v6 bool) (netip.Prefix, bool) {
	if dest == "default" {
		if v6 {
			return netip.PrefixFrom(netip.IPv6Unspecified(), 0), true
		}
		return netip.PrefixFrom(netip.IPv4Unspecified(), 0), true
	}
	addrPart, bitsPart, hasBits := strings.Cut(dest, "/")
	if pct := strings.Index(addrPart, "%"); pct >= 0 {
		addrPart = addrPart[:pct]
	}
	if v6 {
		addr, err := netip.ParseAddr(addrPart)
		if err != nil || !addr.Is6() {
			return netip.Prefix{}, false
		}
		bits := 128
		if hasBits {
			if bits, err = strconv.Atoi(bitsPart); err != nil || bits < 0 || bits > 128 {
				return netip.Prefix{}, false
			}
		}
		return netip.PrefixFrom(addr, bits).Masked(), true
	}
	octets := strings.Split(addrPart, ".")
	if len(octets) == 0 || len(octets) > 4 {
		return netip.Prefix{}, false
	}
	var raw [4]byte
	for i, o := range octets {
		v, err := strconv.Atoi(o)
		if err != nil || v < 0 || v > 255 {
			return netip.Prefix{}, false
		}
		raw[i] = byte(v)
	}
	bits := 8 * len(octets)
	if hasBits {
		var err error
		if bits, err = strconv.Atoi(bitsPart); err != nil || bits < 0 || bits > 32 {
			return netip.Prefix{}, false
		}
	}
	return netip.PrefixFrom(netip.AddrFrom4(raw), bits).Masked(), true
}

// parseNetstatRoutes extracts the unscoped, non-cloned routes from `netstat -rn -f inet[6]`.
// Interface-scoped (I) routes and per-host clones (W) are skipped so longest-prefix match over
// the result mirrors what the kernel picks for an ordinary unbound socket.
func parseNetstatRoutes(output string, v6 bool) []routeEntry {
	var out []routeEntry
	for _, line := range strings.Split(output, "\n") {
		fields := strings.Fields(line)
		if len(fields) < 4 || fields[0] == "Destination" {
			continue
		}
		flags := fields[2]
		if strings.ContainsAny(flags, "IWRB") {
			continue
		}
		var iface string
		for idx := 3; idx < len(fields); idx++ {
			if _, err := strconv.Atoi(fields[idx]); err == nil {
				continue
			}
			iface = fields[idx]
			break
		}
		if iface == "" {
			continue
		}
		pfx, ok := parseNetstatDestination(fields[0], v6)
		if !ok {
			continue
		}
		out = append(out, routeEntry{prefix: pfx, iface: iface, virtual: isVirtualInterfaceName(iface)})
	}
	return out
}

func lookupRoute(entries []routeEntry, ip netip.Addr) (routeEntry, bool) {
	best, found := routeEntry{}, false
	for _, e := range entries {
		if e.prefix.Contains(ip) && (!found || e.prefix.Bits() > best.prefix.Bits()) {
			best, found = e, true
		}
	}
	return best, found
}

// isPrivateTarget reports RFC1918 / ULA / CGNAT (Tailscale-style) destinations.
func isPrivateTarget(ip netip.Addr) bool {
	return ip.IsPrivate() || netip.MustParsePrefix("100.64.0.0/10").Contains(ip)
}

func decideBypassForChosenRoute(entries []routeEntry, r routeEntry, ip netip.Addr) bool {
	u := ip.Unmap()
	if !u.IsValid() || u.IsLoopback() || u.IsUnspecified() || u.IsMulticast() || u.IsLinkLocalUnicast() || isFakeIP(u) {
		return false
	}
	if !r.isVirtual() {
		return false
	}
	proxyLike := false
	for _, e := range entries {
		if e.iface == r.iface && isBroadUnicastPrefix(e.prefix) {
			proxyLike = true
			break
		}
	}
	if !proxyLike {
		return false // split-tunnel VPN: only specific networks go through it
	}
	if isPrivateTarget(u) && r.prefix.Bits() >= 8 {
		return false // explicit private-network route on the tunnel (Tailscale / corporate VPN)
	}
	return true
}

// decideBypassForRoute decides whether a socket to ip should be pinned to the physical NIC.
// We only step around *proxy-style* TUNs (Clash/Surge/sing-box/Shadowrocket): those own a default
// route or a set of very broad unicast split routes (0/1, 128/1, 1/8, 2/7, 4/6 ...). Multicast
// routes (224.0.0.0/4, ff00::/8) and real VPNs that route specific networks (corporate split
// tunnels, Tailscale 100.64/10, WireGuard 10.x) are left alone so connectivity is never broken.
func decideBypassForRoute(entries []routeEntry, ip netip.Addr) bool {
	u := ip.Unmap()
	if !u.IsValid() || u.IsLoopback() || u.IsUnspecified() || u.IsMulticast() || u.IsLinkLocalUnicast() || isFakeIP(u) {
		return false
	}
	r, ok := lookupRoute(entries, u)
	if !ok {
		return false
	}
	return decideBypassForChosenRoute(entries, r, u)
}

// shouldBypassForSnapshot is the pure decision function used by shouldBypassTUNFor and tests.
// Bypassing is only permitted when at least one non-virtual interface holds a default route
// for the target address family, guaranteeing we never divert traffic away from an uplink
// (such as macOS ppp0 PPPoE) onto a gateway-less carrier NIC.
func shouldBypassForSnapshot(snap routingSnapshot, ip netip.Addr) bool {
	if !ip.IsValid() {
		return false
	}
	u := ip.Unmap()
	if !snap.hasPhysicalDefault(u.Is6()) {
		return false
	}
	return decideBypassForRoute(snap.entriesForFamily(u.Is6()), u)
}

// shouldBypassTUNFor reports whether the system would send traffic for ip into a proxy TUN.
func shouldBypassTUNFor(ip netip.Addr) bool {
	if !supportsPhysicalInterfaceBind() || !ip.IsValid() {
		return false
	}
	u := ip.Unmap()
	snap := getRoutingSnapshot()
	if !snap.hasPhysicalDefault(u.Is6()) {
		return false
	}
	entries := snap.entriesForFamily(u.Is6())
	if best, ok := lookupPlatformBestRoute(u); ok {
		return decideBypassForChosenRoute(entries, best, u)
	}
	return decideBypassForRoute(entries, u)
}

// hasProxyTUN reports whether a proxy-style TUN (a virtual interface owning a default route or
// very broad unicast split routes) is present in the given routing table.
func hasProxyTUN(entries []routeEntry) bool {
	for _, e := range entries {
		if isBroadUnicastPrefix(e.prefix) && e.isVirtual() {
			return true
		}
	}
	return false
}

// meshUDPBindInterfaceForSnapshot is the pure decision function for pinning MagicSock's main UDP
// socket: requires both an active proxy-style TUN and a physical default-route uplink for the
// target address family.
func meshUDPBindInterfaceForSnapshot(snap routingSnapshot, ifaces []physicalIfaceInfo, v6 bool) int {
	if !snap.hasPhysicalDefault(v6) {
		return 0
	}
	if !hasProxyTUN(snap.entriesForFamily(v6)) {
		return 0
	}
	idx, _ := selectPhysicalInterfaceFromList(ifaces, netip.Addr{}, v6)
	return idx
}

func meshUDPBindInterfaceWithSnapshot(snap routingSnapshot, v6 bool) int {
	if !supportsPhysicalInterfaceBind() {
		return 0
	}
	if !snap.hasPhysicalDefault(v6) || !hasProxyTUN(snap.entriesForFamily(v6)) {
		return 0
	}
	return meshUDPBindInterfaceForSnapshot(snap, getPhysicalInterfacesCached(), v6)
}

// meshUDPBindInterface returns the physical interface MagicSock's main UDP socket should be pinned
// to, or 0 for normal routing. That socket talks to many peers, so the decision is global: pin while
// a proxy TUN is capturing general traffic and a physical default uplink exists.
func meshUDPBindInterface(v6 bool) int {
	if !supportsPhysicalInterfaceBind() {
		return 0
	}
	return meshUDPBindInterfaceWithSnapshot(getRoutingSnapshot(), v6)
}

// bypassInterfaceFor returns the physical interface to pin a socket to for ip, or 0 when the
// socket should keep normal system routing.
func bypassInterfaceFor(ip netip.Addr) int {
	if !shouldBypassTUNFor(ip) {
		return 0
	}
	idx, _ := selectPhysicalInterfaceForTarget(ip)
	return idx
}

// parseScutilRealDNSServers parses `scutil --dns` output and extracts non-loopback, non-Fake-IP DNS servers.
func parseScutilRealDNSServers(output string) []string {
	seen := make(map[string]bool)
	var out []string
	for _, line := range strings.Split(output, "\n") {
		trimmed := strings.TrimSpace(line)
		if !strings.HasPrefix(trimmed, "nameserver[") {
			continue
		}
		colon := strings.Index(trimmed, ":")
		if colon < 0 {
			continue
		}
		rawIP := strings.TrimSpace(trimmed[colon+1:])
		if rawIP == "" {
			continue
		}
		// Strip IPv6 zone if present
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

func getBypassDNSServers() []string {
	now := time.Now()
	localDNSMu.Lock()
	var local []string
	if len(localDNSCache) > 0 && now.Before(localDNSExpires) {
		local = append([]string(nil), localDNSCache...)
		localDNSMu.Unlock()
	} else {
		localDNSMu.Unlock()
		local = discoverLocalNonFakeDNSServers()
		localDNSMu.Lock()
		localDNSCache = local
		localDNSExpires = time.Now().Add(10 * time.Second)
		localDNSMu.Unlock()
	}

	seen := make(map[string]bool, len(local)+len(bypassFallbackDNSServers))
	out := make([]string, 0, len(local)+len(bypassFallbackDNSServers))
	for _, s := range local {
		if !seen[s] {
			seen[s] = true
			out = append(out, s)
		}
	}
	for _, s := range bypassFallbackDNSServers {
		if !seen[s] {
			seen[s] = true
			out = append(out, s)
		}
	}
	return out
}

func filterRealIPs(addrs []netip.Addr, ipNet string) []netip.Addr {
	out := make([]netip.Addr, 0, len(addrs))
	seen := make(map[netip.Addr]bool, len(addrs))
	for _, a := range addrs {
		u := a.Unmap()
		if !u.IsValid() || u.IsUnspecified() || isFakeIP(u) {
			continue
		}
		if ipNet == "ip4" && !u.Is4() {
			continue
		}
		if ipNet == "ip6" && !u.Is6() {
			continue
		}
		if !seen[u] {
			seen[u] = true
			out = append(out, u)
		}
	}
	return out
}

func lookupViaPhysicalDNSServer(ctx context.Context, dnsServer, ipNet, host string) ([]netip.Addr, error) {
	dnsHost, _, err := net.SplitHostPort(dnsServer)
	if err != nil {
		return nil, err
	}
	dnsIP, err := netip.ParseAddr(dnsHost)
	if err != nil {
		return nil, err
	}
	// Pin the DNS socket only when the system would push it into a proxy TUN (which may hijack :53).
	// VPN / LAN resolvers keep normal routing.
	ifIdx := bypassInterfaceFor(dnsIP)
	resolver := &net.Resolver{
		PreferGo: true,
		Dial: func(dctx context.Context, network, _ string) (net.Conn, error) {
			dialer := &net.Dialer{
				Timeout: 1200 * time.Millisecond,
				Control: makeBindInterfaceControl(ifIdx),
			}
			return dialer.DialContext(dctx, network, dnsServer)
		},
	}
	lookupCtx, cancel := context.WithTimeout(ctx, 1500*time.Millisecond)
	defer cancel()
	ips, err := resolver.LookupNetIP(lookupCtx, ipNet, host)
	if err != nil {
		return nil, err
	}
	filtered := filterRealIPs(ips, ipNet)
	if len(filtered) == 0 {
		return nil, errors.New("no non-fake IP returned")
	}
	return filtered, nil
}

// raceDNSServers queries servers concurrently and returns the first non-fake answer.
func raceDNSServers(ctx context.Context, servers []string, ipNet, host string) []netip.Addr {
	if len(servers) == 0 {
		return nil
	}
	bctx, cancel := context.WithTimeout(ctx, 1600*time.Millisecond)
	defer cancel()
	resCh := make(chan []netip.Addr, len(servers))
	var wg sync.WaitGroup
	for _, srv := range servers {
		wg.Add(1)
		go func(s string) {
			defer wg.Done()
			if addrs, err := lookupViaPhysicalDNSServer(bctx, s, ipNet, host); err == nil && len(addrs) > 0 {
				resCh <- addrs
			}
		}(srv)
	}
	go func() {
		wg.Wait()
		close(resCh)
	}()
	select {
	case addrs, ok := <-resCh:
		if ok {
			return addrs
		}
	case <-bctx.Done():
	}
	return nil
}

// resolveHostBypassTUN resolves host to real (non-Fake-IP) addresses.
// Order, least intrusive first:
//  1. the system resolver, accepted as-is when it returns real addresses (respects /etc/hosts,
//     split DNS, VPN resolvers);
//  2. the machine's own non-fake DNS servers from `scutil --dns`;
//  3. public resolvers as a last resort.
func resolveHostBypassTUN(ctx context.Context, ipNet, host string) ([]netip.Addr, error) {
	trimmed := strings.Trim(strings.TrimSpace(host), "[]")
	if trimmed == "" {
		return nil, errors.New("empty host")
	}
	if ip, err := netip.ParseAddr(trimmed); err == nil {
		u := ip.Unmap()
		if ipNet == "ip4" && !u.Is4() {
			return nil, fmt.Errorf("address %s is not IPv4", trimmed)
		}
		if ipNet == "ip6" && !u.Is6() {
			return nil, fmt.Errorf("address %s is not IPv6", trimmed)
		}
		return []netip.Addr{u}, nil
	}
	if isLoopbackHost(trimmed) {
		if ipNet == "ip6" {
			return []netip.Addr{netip.MustParseAddr("::1")}, nil
		}
		return []netip.Addr{netip.MustParseAddr("127.0.0.1")}, nil
	}

	cacheKey := ipNet + "|" + strings.ToLower(trimmed)
	now := time.Now()
	bypassDNSMu.Lock()
	if rec, ok := bypassDNSCache[cacheKey]; ok && now.Before(rec.expiresAt) && len(rec.addrs) > 0 {
		out := append([]netip.Addr(nil), rec.addrs...)
		bypassDNSMu.Unlock()
		return out, nil
	}
	bypassDNSMu.Unlock()

	var resolved []netip.Addr
	sysCtx, sysCancel := context.WithTimeout(ctx, 1200*time.Millisecond)
	if ips, err := net.DefaultResolver.LookupNetIP(sysCtx, ipNet, trimmed); err == nil {
		resolved = filterRealIPs(ips, ipNet)
	}
	sysCancel()

	if len(resolved) == 0 {
		servers := getBypassDNSServers()
		var local, public []string
		isFallback := make(map[string]bool, len(bypassFallbackDNSServers))
		for _, s := range bypassFallbackDNSServers {
			isFallback[s] = true
		}
		for _, s := range servers {
			if isFallback[s] {
				public = append(public, s)
			} else {
				local = append(local, s)
			}
		}
		if resolved = raceDNSServers(ctx, local, ipNet, trimmed); len(resolved) == 0 {
			resolved = raceDNSServers(ctx, public, ipNet, trimmed)
		}
	}

	if len(resolved) == 0 {
		return nil, fmt.Errorf("resolve %s bypassing TUN failed", host)
	}

	// Prefer IPv4 first when ipNet == "ip" for predictable LAN/WAN SSH & Mesh compatibility.
	if ipNet == "ip" {
		sort.SliceStable(resolved, func(i, j int) bool {
			return resolved[i].Is4() && !resolved[j].Is4()
		})
	}

	bypassDNSMu.Lock()
	bypassDNSCache[cacheKey] = cachedDNSRecord{
		addrs:     append([]netip.Addr(nil), resolved...),
		expiresAt: time.Now().Add(120 * time.Second),
	}
	bypassDNSMu.Unlock()
	return resolved, nil
}

func ipNetworkForProto(network string) string {
	switch network {
	case "tcp4", "udp4", "ip4":
		return "ip4"
	case "tcp6", "udp6", "ip6":
		return "ip6"
	default:
		return "ip"
	}
}

func resolveUDPAddrBypassTUN(ctx context.Context, network, addr string, bypass bool) (*net.UDPAddr, error) {
	if !bypass || !supportsPhysicalInterfaceBind() {
		return net.ResolveUDPAddr(network, addr)
	}
	host, portStr, err := net.SplitHostPort(strings.TrimSpace(addr))
	if err != nil {
		return nil, err
	}
	port, err := strconv.Atoi(portStr)
	if err != nil || port < 0 || port > 65535 {
		return nil, fmt.Errorf("invalid port %q", portStr)
	}
	if isLoopbackHost(host) {
		return net.ResolveUDPAddr(network, addr)
	}
	addrs, err := resolveHostBypassTUN(ctx, ipNetworkForProto(network), host)
	if err != nil || len(addrs) == 0 {
		return net.ResolveUDPAddr(network, addr)
	}
	chosen := addrs[0]
	return &net.UDPAddr{IP: chosen.AsSlice(), Port: port}, nil
}

func concreteDialNetwork(network string, ip netip.Addr) string {
	switch network {
	case "tcp":
		if ip.Is6() {
			return "tcp6"
		}
		return "tcp4"
	case "udp":
		if ip.Is6() {
			return "udp6"
		}
		return "udp4"
	}
	return network
}

// dialContextBypassTUN dials with per-socket physical interface binding (IP_BOUND_IF) only when the
// system route to the destination goes into a proxy TUN. It never mutates OS routes, DNS settings or
// the environment of any shell. If the pinned path fails it falls back to normal system routing, so
// enabling the bypass can never make a destination less reachable than it is without it.
func dialContextBypassTUN(ctx context.Context, network, addr string, bypass bool) (net.Conn, error) {
	plainDial := func(dctx context.Context, dnet, daddr string, control func(string, string, syscall.RawConn) error) (net.Conn, error) {
		d := &net.Dialer{Timeout: 10 * time.Second, KeepAlive: 15 * time.Second, Control: control}
		conn, err := d.DialContext(dctx, dnet, daddr)
		if err == nil {
			if tc, ok := conn.(*net.TCPConn); ok {
				applyInteractiveTCPSocketOptions(tc)
			}
		}
		return conn, err
	}
	if !bypass || !supportsPhysicalInterfaceBind() {
		return plainDial(ctx, network, addr, nil)
	}

	host, portStr, err := net.SplitHostPort(strings.TrimSpace(addr))
	if err != nil {
		return nil, err
	}
	if isLoopbackHost(host) {
		return plainDial(ctx, network, addr, nil)
	}

	addrs, err := resolveHostBypassTUN(ctx, ipNetworkForProto(network), host)
	if err != nil || len(addrs) == 0 {
		return plainDial(ctx, network, addr, nil)
	}

	var lastErr error
	triedPinned := false
	for _, ip := range addrs {
		if ctx.Err() != nil {
			return nil, ctx.Err()
		}
		target := net.JoinHostPort(ip.String(), portStr)
		dialNet := concreteDialNetwork(network, ip)
		ifIdx := bypassInterfaceFor(ip)
		if ifIdx <= 0 {
			// System route does not go through a proxy TUN: keep the OS's own path.
			conn, derr := plainDial(ctx, dialNet, target, nil)
			if derr == nil {
				return conn, nil
			}
			lastErr = derr
			continue
		}
		// Give the pinned attempt at most half of the remaining budget so a fallback still fits.
		attempt := 6 * time.Second
		if dl, ok := ctx.Deadline(); ok {
			if half := time.Until(dl) / 2; half < attempt {
				attempt = half
			}
		}
		triedPinned = true
		actx, cancel := context.WithTimeout(ctx, attempt)
		conn, derr := plainDial(actx, dialNet, target, makeBindInterfaceControl(ifIdx))
		cancel()
		if derr == nil {
			return conn, nil
		}
		lastErr = derr
	}
	if ctx.Err() != nil {
		return nil, ctx.Err()
	}
	if !triedPinned && lastErr != nil {
		// Every candidate already went through normal system routing; retrying would only double the wait.
		return nil, lastErr
	}
	// Last resort: exactly what the system would have done without the bypass.
	if conn, derr := plainDial(ctx, network, addr, nil); derr == nil {
		return conn, nil
	} else if lastErr == nil {
		lastErr = derr
	}
	return nil, lastErr
}

// DialDirectBypassTUN dials a direct TCP connection bypassing proxy TUN interfaces on supported platforms.
func DialDirectBypassTUN(ctx context.Context, addr string) (net.Conn, error) {
	return dialContextBypassTUN(ctx, "tcp", addr, true)
}

// RunDirectDial implements `sshmon-netd direct-dial --target <host:port> [--timeout 30]`.
// Used as an OpenSSH ProxyCommand so direct SSH/SFTP/monitor TCP connections bypass TUN proxies
// via physical interface binding without affecting the remote terminal's network environment.
func RunDirectDial(ctx context.Context, target string, timeoutSeconds int, stdin io.Reader, stdout io.Writer) error {
	host, portStr, err := net.SplitHostPort(strings.TrimSpace(target))
	if err != nil || strings.TrimSpace(host) == "" {
		return fmt.Errorf("invalid --target %q: expected host:port", target)
	}
	port, err := strconv.Atoi(portStr)
	if err != nil || port < 1 || port > 65535 {
		return fmt.Errorf("invalid target port %q", portStr)
	}
	if timeoutSeconds < 3 || timeoutSeconds > 300 {
		timeoutSeconds = 30
	}

	dialCtx, cancel := context.WithTimeout(ctx, time.Duration(timeoutSeconds)*time.Second)
	conn, err := dialContextBypassTUN(dialCtx, "tcp", net.JoinHostPort(host, portStr), true)
	cancel()
	if err != nil {
		return err
	}
	defer conn.Close()

	// Cancel blocking reads immediately when ctx is canceled (e.g. SIGTERM from ssh exit).
	doneWatcher := make(chan struct{})
	defer close(doneWatcher)
	go func() {
		select {
		case <-ctx.Done():
			_ = conn.Close()
		case <-doneWatcher:
		}
	}()

	// Half-close write side when stdin reaches EOF, but keep pumping conn -> stdout until the remote
	// peer closes (standard ProxyCommand / netcat semantics so one-shot SSH commands never lose trailing stdout).
	stdinErrCh := make(chan error, 1)
	go func() {
		_, cpErr := io.Copy(conn, stdin)
		if tc, ok := conn.(*net.TCPConn); ok {
			_ = tc.CloseWrite()
		}
		stdinErrCh <- cpErr
	}()

	_, stdoutErr := io.Copy(stdout, conn)
	_ = conn.Close()

	if stdoutErr != nil && !errors.Is(stdoutErr, io.EOF) && !errors.Is(stdoutErr, net.ErrClosed) && ctx.Err() == nil {
		return stdoutErr
	}
	select {
	case inErr := <-stdinErrCh:
		if inErr != nil && !errors.Is(inErr, io.EOF) && !errors.Is(inErr, net.ErrClosed) && ctx.Err() == nil {
			return inErr
		}
	default:
	}
	return nil
}
