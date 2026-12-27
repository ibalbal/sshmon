package bypass

import (
	"context"
	"errors"
	"fmt"
	"net"
	"net/netip"
	"sort"
	"strings"
	"sync"
	"syscall"
	"time"
)

func getLocalNonFakeDNSServers() []string {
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
	seen := make(map[string]bool, len(local))
	out := make([]string, 0, len(local))
	for _, s := range local {
		if s == "" || seen[s] {
			continue
		}
		host, _, err := net.SplitHostPort(s)
		if err != nil {
			continue
		}
		ip, err := netip.ParseAddr(strings.Trim(host, "[]"))
		if err != nil {
			continue
		}
		u := ip.Unmap()
		if !u.IsValid() || u.IsLoopback() || u.IsUnspecified() || u.IsLinkLocalUnicast() || isFakeIP(u) {
			continue
		}
		seen[s] = true
		out = append(out, s)
	}
	return out
}

func filterRealIPsForMode(addrs []netip.Addr, ipNet string, strict bool) []netip.Addr {
	filtered := filterRealIPs(addrs, ipNet)
	if !strict || len(filtered) == 0 {
		return filtered
	}
	out := make([]netip.Addr, 0, len(filtered))
	for _, u := range filtered {
		if u.IsLoopback() {
			continue
		}
		out = append(out, u)
	}
	return out
}

func lookupViaPhysicalDNSServerWithRuntime(ctx context.Context, rt egressDialRuntime, dnsServer, ipNet, host string, strict bool, purpose EgressPurpose) ([]netip.Addr, error) {
	dnsHost, _, err := net.SplitHostPort(dnsServer)
	if err != nil {
		return nil, err
	}
	dnsIP, err := netip.ParseAddr(dnsHost)
	if err != nil {
		return nil, err
	}
	snap := rt.routingSnapshot()
	ifaces := rt.physicalInterfaces()
	ifIdx, needBind, routeErr := resolveBindInterfaceForTarget(snap, ifaces, rt.platformBestRoute, dnsIP, strict, EgressDNS)
	if routeErr != nil {
		return nil, routeErr
	}
	var ctrl func(string, string, syscall.RawConn) error
	if needBind {
		ctrl = rt.bindControl(ifIdx, strict, EgressDNS)
	}
	resolver := &net.Resolver{
		PreferGo: true,
		Dial: func(dctx context.Context, network, _ string) (net.Conn, error) {
			dialCtx, cancel := context.WithTimeout(dctx, 1200*time.Millisecond)
			defer cancel()
			if rt.dial != nil {
				return rt.dial(dialCtx, network, dnsServer, ctrl, false)
			}
			dialer := &net.Dialer{
				Timeout: 1200 * time.Millisecond,
				Control: ctrl,
			}
			return dialer.DialContext(dialCtx, network, dnsServer)
		},
	}
	lookupCtx, cancel := context.WithTimeout(ctx, 1500*time.Millisecond)
	defer cancel()
	ips, err := resolver.LookupNetIP(lookupCtx, ipNet, host)
	if err != nil {
		return nil, err
	}
	filtered := filterRealIPsForMode(ips, ipNet, strict)
	if len(filtered) == 0 {
		return nil, errors.New("no authorized non-fake IP returned")
	}
	return filtered, nil
}

func raceDNSServersWithRuntime(ctx context.Context, rt egressDialRuntime, servers []string, ipNet, host string, strict bool, purpose EgressPurpose) []netip.Addr {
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
			if bctx.Err() != nil {
				return
			}
			queryFn := rt.queryDNSServer
			if queryFn == nil {
				queryFn = func(qctx context.Context, dnsServer, qNet, qHost string, qStrict bool, qPurpose EgressPurpose) ([]netip.Addr, error) {
					return lookupViaPhysicalDNSServerWithRuntime(qctx, rt, dnsServer, qNet, qHost, qStrict, qPurpose)
				}
			}
			if addrs, err := queryFn(bctx, s, ipNet, host, strict, purpose); err == nil && len(addrs) > 0 {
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

// dnsCacheKey partitions cached answers by both enforcement mode (strict vs best-effort)
// and resolver source (local vs public). Strict lookups never reuse best-effort / system
// resolver entries, and AllowPublicDNSFallback=false never reuses public-DNS entries.
func dnsCacheKey(strict, fromPublic bool, ipNet, host string) string {
	modeScope := "best"
	if strict {
		modeScope = "strict"
	}
	srcScope := "local"
	if fromPublic {
		srcScope = "public"
	}
	return modeScope + "|" + srcScope + "|" + ipNet + "|" + strings.ToLower(host)
}

// strictLoopbackLiteral accepts ONLY verified loopback IP literals (127.0.0.0/8, ::1)
// or exact "localhost" (resolved directly to a literal loopback IP without touching OS DNS).
// Subdomains such as "*.localhost" are NOT treated as loopback under EgressBypassStrict
// because host resolver configurations may map them to non-loopback addresses.
func strictLoopbackLiteral(ipNet, host string) (netip.Addr, bool) {
	h := strings.Trim(strings.TrimSpace(host), "[]")
	if h == "" {
		return netip.Addr{}, false
	}
	if ip, err := netip.ParseAddr(h); err == nil {
		u := ip.Unmap()
		if !u.IsLoopback() {
			return netip.Addr{}, false
		}
		if ipNet == "ip4" && !u.Is4() {
			return netip.Addr{}, false
		}
		if ipNet == "ip6" && !u.Is6() {
			return netip.Addr{}, false
		}
		return u, true
	}
	if strings.EqualFold(h, "localhost") {
		if ipNet == "ip6" {
			return netip.MustParseAddr("::1"), true
		}
		return netip.MustParseAddr("127.0.0.1"), true
	}
	return netip.Addr{}, false
}

// resolveHostWithRuntime resolves host to real (non-Fake-IP) addresses.
//
// Under EgressBypassStrict:
//   - System resolver (net.DefaultResolver) is NEVER called (prevents unbound OS/TUN DNS leaks).
//   - Only configured non-Fake-IP local DNS servers pinned to a physical NIC are queried;
//   - Hardcoded public DNS servers are queried (strictly pinned) ONLY when
//     decision.AllowPublicDNSFallback == true;
//   - Failure returns RouteUnavailable(purpose, ...).
//
// Under EgressBypassBestEffort:
//  1. system resolver (accepted when returning real non-Fake-IP addresses);
//  2. host's configured non-Fake-IP DNS servers via physical NIC;
//  3. hardcoded public DNS fallback ONLY when decision.AllowPublicDNSFallback == true.
func resolveHostWithRuntime(ctx context.Context, rt egressDialRuntime, ipNet, host string, purpose EgressPurpose, decision DialEgressDecision) ([]netip.Addr, error) {
	trimmed := strings.Trim(strings.TrimSpace(host), "[]")
	if trimmed == "" {
		return nil, errors.New("empty host")
	}
	strict := decision.Mode == EgressBypassStrict
	if ip, err := netip.ParseAddr(trimmed); err == nil {
		u := ip.Unmap()
		if strict && isFakeIP(u) {
			return nil, RouteUnavailable(purpose, "fake-IP address cannot bypass TUN in strict egress mode", nil)
		}
		if ipNet == "ip4" && !u.Is4() {
			return nil, fmt.Errorf("address %s is not IPv4", trimmed)
		}
		if ipNet == "ip6" && !u.Is6() {
			return nil, fmt.Errorf("address %s is not IPv6", trimmed)
		}
		return []netip.Addr{u}, nil
	}
	if strict {
		if lb, ok := strictLoopbackLiteral(ipNet, trimmed); ok {
			return []netip.Addr{lb}, nil
		}
	} else if isLoopbackHost(trimmed) {
		if ipNet == "ip6" {
			return []netip.Addr{netip.MustParseAddr("::1")}, nil
		}
		return []netip.Addr{netip.MustParseAddr("127.0.0.1")}, nil
	}

	if !rt.skipDNSCache {
		now := time.Now()
		localKey := dnsCacheKey(strict, false, ipNet, trimmed)
		bypassDNSMu.Lock()
		if rec, ok := bypassDNSCache[localKey]; ok && now.Before(rec.expiresAt) && len(rec.addrs) > 0 {
			out := append([]netip.Addr(nil), rec.addrs...)
			bypassDNSMu.Unlock()
			return out, nil
		}
		if decision.AllowPublicDNSFallback {
			pubKey := dnsCacheKey(strict, true, ipNet, trimmed)
			if rec, ok := bypassDNSCache[pubKey]; ok && now.Before(rec.expiresAt) && len(rec.addrs) > 0 {
				out := append([]netip.Addr(nil), rec.addrs...)
				bypassDNSMu.Unlock()
				return out, nil
			}
		}
		bypassDNSMu.Unlock()
	}

	var resolved []netip.Addr
	fromPublic := false

	if !strict {
		sysCtx, sysCancel := context.WithTimeout(ctx, 1200*time.Millisecond)
		if ips, err := rt.systemLookupNetIP(sysCtx, ipNet, trimmed); err == nil {
			resolved = filterRealIPs(ips, ipNet)
		}
		sysCancel()
	}

	if len(resolved) == 0 {
		localServers := rt.localDNSServers()
		resolved = filterRealIPsForMode(raceDNSServersWithRuntime(ctx, rt, localServers, ipNet, trimmed, strict, purpose), ipNet, strict)
	}
	if len(resolved) == 0 && decision.AllowPublicDNSFallback {
		publicServers := rt.publicDNSServers()
		resolved = filterRealIPsForMode(raceDNSServersWithRuntime(ctx, rt, publicServers, ipNet, trimmed, strict, purpose), ipNet, strict)
		if len(resolved) > 0 {
			fromPublic = true
		}
	}

	if len(resolved) == 0 {
		if strict {
			reason := "no authorized physically-bound DNS resolver returned a real address"
			if !decision.AllowPublicDNSFallback {
				reason = "no local physically-bound DNS resolver returned a real address (public DNS fallback disabled)"
			}
			return nil, RouteUnavailable(purpose, reason, nil)
		}
		return nil, fmt.Errorf("resolve %s bypassing TUN failed", host)
	}

	if ipNet == "ip" {
		sort.SliceStable(resolved, func(i, j int) bool {
			return resolved[i].Is4() && !resolved[j].Is4()
		})
	}

	if !rt.skipDNSCache {
		cacheKey := dnsCacheKey(strict, fromPublic, ipNet, trimmed)
		bypassDNSMu.Lock()
		bypassDNSCache[cacheKey] = cachedDNSRecord{
			addrs:     append([]netip.Addr(nil), resolved...),
			expiresAt: time.Now().Add(120 * time.Second),
		}
		bypassDNSMu.Unlock()
	}
	return resolved, nil
}
