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
	"time"
)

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

	bypassDNSMu      sync.Mutex
	bypassDNSCache   = make(map[string]cachedDNSRecord)
	localDNSMu       sync.Mutex
	localDNSCache    []string
	localDNSExpires  time.Time
)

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
	defV4, defV6 := discoverDefaultPhysicalInterfaceNames()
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
		if isVirtualInterfaceName(iface.Name) {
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
// 1. Loopback / unspecified -> (0, "") so loopback never binds to a physical NIC.
// 2. Direct subnet match (longest prefix wins) -> preserves dual-NIC LAN routing.
// 3. Primary default physical interface for target's address family.
// 4. First active physical interface with a usable address of that family.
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

	// Fallback: first active physical interface with an address in this family.
	for _, iface := range ifaces {
		if wantV6 {
			if len(iface.IPv6) > 0 {
				return iface.Index, iface.Name
			}
		} else {
			if len(iface.IPv4) > 0 {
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
	ifIdx, _ := selectPhysicalInterfaceForTarget(dnsIP)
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

// resolveHostBypassTUN resolves host to real IP addresses bypassing Fake-IP (198.18.0.0/15) TUN proxies.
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

	servers := getBypassDNSServers()
	// Race up to first 3 DNS servers concurrently for low-latency resolution; fall back to remaining if needed.
	queryBatch := func(batch []string) []netip.Addr {
		if len(batch) == 0 {
			return nil
		}
		bctx, cancel := context.WithTimeout(ctx, 1600*time.Millisecond)
		defer cancel()
		resCh := make(chan []netip.Addr, len(batch))
		var wg sync.WaitGroup
		for _, srv := range batch {
			wg.Add(1)
			go func(s string) {
				defer wg.Done()
				if addrs, err := lookupViaPhysicalDNSServer(bctx, s, ipNet, trimmed); err == nil && len(addrs) > 0 {
					select {
					case resCh <- addrs:
					default:
					}
				}
			}(srv)
		}
		go func() {
			wg.Wait()
			close(resCh)
		}()
		select {
		case addrs, ok := <-resCh:
			if ok && len(addrs) > 0 {
				return addrs
			}
		case <-bctx.Done():
		}
		return nil
	}

	var resolved []netip.Addr
	if len(servers) <= 3 {
		resolved = queryBatch(servers)
	} else {
		resolved = queryBatch(servers[:3])
		if len(resolved) == 0 {
			resolved = queryBatch(servers[3:])
		}
	}

	// Graceful fallback to system resolver ONLY if it yields real (non-Fake-IP) addresses
	// (e.g., private intranet domains resolved by /etc/hosts or corporate DNS).
	if len(resolved) == 0 {
		sysCtx, cancel := context.WithTimeout(ctx, 1500*time.Millisecond)
		ips, err := net.DefaultResolver.LookupNetIP(sysCtx, ipNet, trimmed)
		cancel()
		if err == nil {
			resolved = filterRealIPs(ips, ipNet)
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
		expiresAt: time.Now().Add(30 * time.Second),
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

// dialContextBypassTUN dials TCP/UDP with per-socket physical interface binding (IP_BOUND_IF)
// and Fake-IP-proof DNS when bypass is true. Strictly per-socket: never mutates OS routes or shell env.
func dialContextBypassTUN(ctx context.Context, network, addr string, bypass bool) (net.Conn, error) {
	baseDialer := &net.Dialer{
		Timeout:   10 * time.Second,
		KeepAlive: 15 * time.Second,
	}
	if !bypass || !supportsPhysicalInterfaceBind() {
		conn, err := baseDialer.DialContext(ctx, network, addr)
		if err == nil {
			if tc, ok := conn.(*net.TCPConn); ok {
				applyInteractiveTCPSocketOptions(tc)
			}
		}
		return conn, err
	}

	host, portStr, err := net.SplitHostPort(strings.TrimSpace(addr))
	if err != nil {
		return nil, err
	}
	if isLoopbackHost(host) {
		conn, err := baseDialer.DialContext(ctx, network, addr)
		if err == nil {
			if tc, ok := conn.(*net.TCPConn); ok {
				applyInteractiveTCPSocketOptions(tc)
			}
		}
		return conn, err
	}

	addrs, err := resolveHostBypassTUN(ctx, ipNetworkForProto(network), host)
	if err != nil || len(addrs) == 0 {
		// Graceful fallback to normal system dial only if resolution failed completely.
		conn, derr := baseDialer.DialContext(ctx, network, addr)
		if derr == nil {
			if tc, ok := conn.(*net.TCPConn); ok {
				applyInteractiveTCPSocketOptions(tc)
			}
		}
		return conn, derr
	}

	var lastErr error
	for _, ip := range addrs {
		if ctx.Err() != nil {
			return nil, ctx.Err()
		}
		ifIdx, _ := selectPhysicalInterfaceForTarget(ip)
		dialNet := network
		if network == "tcp" {
			if ip.Is6() {
				dialNet = "tcp6"
			} else {
				dialNet = "tcp4"
			}
		} else if network == "udp" {
			if ip.Is6() {
				dialNet = "udp6"
			} else {
				dialNet = "udp4"
			}
		}
		d := &net.Dialer{
			Timeout:   10 * time.Second,
			KeepAlive: 15 * time.Second,
			Control:   makeBindInterfaceControl(ifIdx),
		}
		conn, derr := d.DialContext(ctx, dialNet, net.JoinHostPort(ip.String(), portStr))
		if derr == nil {
			if tc, ok := conn.(*net.TCPConn); ok {
				applyInteractiveTCPSocketOptions(tc)
			}
			return conn, nil
		}
		lastErr = derr
	}
	if lastErr != nil {
		return nil, lastErr
	}
	return nil, fmt.Errorf("dial %s failed", addr)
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
