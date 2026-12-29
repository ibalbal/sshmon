package bypass

import (
	"context"
	"encoding/binary"
	"errors"
	"net"
	"net/netip"
	"strings"
	"sync/atomic"
	"syscall"
	"testing"
	"time"

	"sshmon/mesh/proto"
)

func TestEgressPolicyDefaultsAndDecoupling(t *testing.T) {
	allMeshPurposes := []EgressPurpose{
		EgressMeshPeer, EgressCoordination, EgressRelayUDP, EgressRelayWSS, EgressSTUN, EgressDNS,
	}

	t.Run("zero_snapshot_safe_defaults", func(t *testing.T) {
		p := NewPolicyResolver(func() PolicySnapshot {
			return PolicySnapshot{BypassTUNSupported: true}
		})
		sshDec := p.ResolveDialPolicy(EgressDirectSSH, "srv-1")
		if err := sshDec.ValidateForPurpose(EgressDirectSSH); err != nil {
			t.Fatalf("ValidateForPurpose(directSSH): %v", err)
		}
		if sshDec.Mode != EgressDirectOS || sshDec.AllowPublicDNSFallback || sshDec.AllowPublicSTUN || !sshDec.AllowCoordinatorSTUN || sshDec.CanonicalHostKey != "srv-1" {
			t.Fatalf("unexpected default directSSH decision: %+v", sshDec)
		}
		for _, purpose := range allMeshPurposes {
			dec := p.ResolveDialPolicy(purpose, "ignored-host")
			if err := dec.ValidateForPurpose(purpose); err != nil {
				t.Fatalf("ValidateForPurpose(%s): %v", purpose, err)
			}
			if dec.Mode != EgressDirectOS || dec.AllowPublicDNSFallback || dec.AllowPublicSTUN || !dec.AllowCoordinatorSTUN || dec.CanonicalHostKey != "" {
				t.Fatalf("unexpected default %s decision: %+v", purpose, dec)
			}
		}
	})

	t.Run("direct_ssh_bypass_never_enables_mesh_purposes", func(t *testing.T) {
		p := NewPolicyResolver(func() PolicySnapshot {
			return PolicySnapshot{
				BypassTUNSupported: true,
				DirectSSHBypass:    true,
				DirectSSHPerHost:   map[string]proto.BypassOverride{"srv-1": proto.BypassOn, "srv-off": proto.BypassOff},
				MeshBypass:         false,
				StrictEgress:       true,
			}
		})
		if dec := p.ResolveDialPolicy(EgressDirectSSH, "srv-1"); dec.Mode != EgressBypassStrict {
			t.Fatalf("srv-1 directSSH mode = %q, want bypassStrict", dec.Mode)
		}
		if dec := p.ResolveDialPolicy(EgressDirectSSH, "srv-off"); dec.Mode != EgressDirectOS {
			t.Fatalf("srv-off directSSH mode = %q, want directOS", dec.Mode)
		}
		for _, purpose := range allMeshPurposes {
			if dec := p.ResolveDialPolicy(purpose, "srv-1"); dec.Mode != EgressDirectOS || dec.CanonicalHostKey != "" {
				t.Fatalf("directSSH bypass leaked into %s: %+v", purpose, dec)
			}
		}
	})

	t.Run("mesh_bypass_never_enables_direct_ssh", func(t *testing.T) {
		p := NewPolicyResolver(func() PolicySnapshot {
			return PolicySnapshot{
				BypassTUNSupported:     true,
				DirectSSHBypass:        false,
				MeshBypass:             true,
				StrictEgress:           true,
				AllowPublicDNSFallback: true,
				AllowPublicSTUN:        true,
			}
		})
		if dec := p.ResolveDialPolicy(EgressDirectSSH, "srv-1"); dec.Mode != EgressDirectOS || dec.AllowPublicSTUN {
			t.Fatalf("MeshBypass leaked into directSSH: %+v", dec)
		}
		for _, purpose := range allMeshPurposes {
			dec := p.ResolveDialPolicy(purpose, "srv-1")
			wantPubSTUN := purpose == EgressSTUN
			if dec.Mode != EgressBypassStrict || !dec.AllowPublicDNSFallback || dec.AllowPublicSTUN != wantPubSTUN || !dec.AllowCoordinatorSTUN || dec.CanonicalHostKey != "" {
				t.Fatalf("mesh %s decision = %+v, want strict/dns=true/pubSTUN=%t", purpose, dec, wantPubSTUN)
			}
		}
	})

	t.Run("canonical_host_key_normalization", func(t *testing.T) {
		if got := CanonicalDirectSSHHostKey("srv-42", "Example.COM", 2222); got != "srv-42" {
			t.Fatalf("serverRecordID precedence failed: got %q", got)
		}
		if got := CanonicalDirectSSHHostKey("", "Example.COM", 0); got != "example.com:22" {
			t.Fatalf("host:defaultPort = %q, want example.com:22", got)
		}
		if got := CanonicalDirectSSHHostKey("", "[2001:DB8::1]", 2222); got != "[2001:db8::1]:2222" {
			t.Fatalf("IPv6 canonical key = %q, want [2001:db8::1]:2222", got)
		}
	})

	t.Run("unknown_purpose_fails_safe", func(t *testing.T) {
		p := NewPolicyResolver(func() PolicySnapshot {
			return PolicySnapshot{
				BypassTUNSupported:     true,
				DirectSSHBypass:        true,
				MeshBypass:             true,
				StrictEgress:           true,
				AllowPublicDNSFallback: true,
				AllowPublicSTUN:        true,
			}
		})
		dec := p.ResolveDialPolicy(EgressPurpose("bogus"), "srv-1")
		if dec.Mode != EgressDirectOS || dec.AllowPublicDNSFallback || dec.AllowPublicSTUN || dec.CanonicalHostKey != "" {
			t.Fatalf("unknown purpose must fail safe, got %+v", dec)
		}
	})
}

func testProxyTUNSnapshot() (RoutingSnapshot, []physicalIfaceInfo) {
	snap := RoutingSnapshot{
		v4: []routeEntry{
			{prefix: netip.MustParsePrefix("0.0.0.0/0"), iface: "utun4", virtual: true, classified: true},
			{prefix: netip.MustParsePrefix("0.0.0.0/0"), iface: "en0", virtual: false, classified: true},
		},
		defV4: []string{"en0"},
	}
	ifaces := []physicalIfaceInfo{
		{
			Index:       6,
			Name:        "en0",
			IPv4:        []netip.Prefix{netip.MustParsePrefix("192.168.1.50/24")},
			IsDefaultV4: true,
			DefaultRank: 0,
		},
	}
	return snap, ifaces
}

func TestDNSFallbackStrictOptInAndCacheIsolation(t *testing.T) {
	InvalidateCache()
	t.Cleanup(InvalidateCache)

	var publicQueries atomic.Int32
	rt := egressDialRuntime{
		supportsBind:       func() bool { return true },
		routingSnapshot:    func() RoutingSnapshot { s, _ := testProxyTUNSnapshot(); return s },
		physicalInterfaces: func() []physicalIfaceInfo { _, i := testProxyTUNSnapshot(); return i },
		systemLookupNetIP: func(context.Context, string, string) ([]netip.Addr, error) {
			// Simulate Fake-IP TUN proxy returning only 198.18.x.x
			return []netip.Addr{netip.MustParseAddr("198.18.0.42")}, nil
		},
		localDNSServers:  func() []string { return nil },
		publicDNSServers: func() []string { return []string{"1.1.1.1:53", "8.8.8.8:53"} },
		queryDNSServer: func(_ context.Context, srv, _, _ string, _ bool, _ EgressPurpose) ([]netip.Addr, error) {
			publicQueries.Add(1)
			return []netip.Addr{netip.MustParseAddr("203.0.113.77")}, nil
		},
	}

	// Default AllowPublicDNSFallback=false: ZERO public DNS queries, strict mode returns ErrRouteUnavailable.
	_, err := resolveHostWithRuntime(context.Background(), rt, "ip4", "ssh.example.test", EgressDirectSSH, DialEgressDecision{
		Mode:                   EgressBypassStrict,
		AllowPublicDNSFallback: false,
	})
	if !errors.Is(err, ErrRouteUnavailable) {
		t.Fatalf("strict mode without authorized DNS = %v, want ErrRouteUnavailable", err)
	}
	if got := publicQueries.Load(); got != 0 {
		t.Fatalf("public DNS queried %d times while AllowPublicDNSFallback=false, want 0", got)
	}

	// Best-effort with AllowPublicDNSFallback=false ALSO sends ZERO public DNS queries.
	_, err = resolveHostWithRuntime(context.Background(), rt, "ip4", "ssh.example.test", EgressDirectSSH, DialEgressDecision{
		Mode:                   EgressBypassBestEffort,
		AllowPublicDNSFallback: false,
	})
	if err == nil {
		t.Fatal("expected DNS resolution failure when system returns Fake-IP and local/public DNS unavailable")
	}
	if got := publicQueries.Load(); got != 0 {
		t.Fatalf("best-effort queried public DNS %d times while AllowPublicDNSFallback=false, want 0", got)
	}

	// Explicit opt-in AllowPublicDNSFallback=true resolves and caches ONLY under public scope.
	addrs, err := resolveHostWithRuntime(context.Background(), rt, "ip4", "ssh.example.test", EgressDirectSSH, DialEgressDecision{
		Mode:                   EgressBypassStrict,
		AllowPublicDNSFallback: true,
	})
	if err != nil || len(addrs) != 1 || addrs[0] != netip.MustParseAddr("203.0.113.77") {
		t.Fatalf("opt-in public DNS = (%v, %v), want [203.0.113.77]", addrs, err)
	}
	if publicQueries.Load() == 0 {
		t.Fatal("expected opt-in public DNS fallback to query public servers")
	}

	// Turning AllowPublicDNSFallback back to false MUST NOT serve the public-cached entry
	// or issue any new public DNS query (isolated counter prevents false failures from the
	// losing goroutine of the prior parallel AllowPublicDNSFallback=true race).
	var disabledPublicQueries atomic.Int32
	rtDisabled := rt
	rtDisabled.queryDNSServer = func(_ context.Context, srv, _, _ string, _ bool, _ EgressPurpose) ([]netip.Addr, error) {
		disabledPublicQueries.Add(1)
		return []netip.Addr{netip.MustParseAddr("203.0.113.77")}, nil
	}
	_, err = resolveHostWithRuntime(context.Background(), rtDisabled, "ip4", "ssh.example.test", EgressDirectSSH, DialEgressDecision{
		Mode:                   EgressBypassStrict,
		AllowPublicDNSFallback: false,
	})
	if !errors.Is(err, ErrRouteUnavailable) {
		t.Fatalf("cache leak: AllowPublicDNSFallback=false returned %v instead of ErrRouteUnavailable", err)
	}
	if got := disabledPublicQueries.Load(); got != 0 {
		t.Fatalf("unexpected %d public DNS query(ies) after disabling AllowPublicDNSFallback", got)
	}
}

func TestDialStrictFailClosedNeverFallsBackToOSTUN(t *testing.T) {
	proxySnap, physIfaces := testProxyTUNSnapshot()
	noDefaultSnap := RoutingSnapshot{
		v4:    []routeEntry{{prefix: netip.MustParsePrefix("0.0.0.0/0"), iface: "utun4", virtual: true, classified: true}},
		defV4: nil,
	}

	baseRT := func() egressDialRuntime {
		return egressDialRuntime{
			supportsBind:       func() bool { return true },
			routingSnapshot:    func() RoutingSnapshot { return proxySnap },
			physicalInterfaces: func() []physicalIfaceInfo { return physIfaces },
			systemLookupNetIP: func(context.Context, string, string) ([]netip.Addr, error) {
				return []netip.Addr{netip.MustParseAddr("203.0.113.10")}, nil
			},
			localDNSServers:  func() []string { return nil },
			publicDNSServers: func() []string { return []string{"1.1.1.1:53"} },
			boundForIndex:    func(ifIdx int) Bound { return Bound{Index: ifIdx, Name: "en0"} },
			skipDNSCache:     true,
		}
	}

	t.Run("strict_bind_unsupported_fails_closed_zero_dials", func(t *testing.T) {
		rt := baseRT()
		rt.supportsBind = func() bool { return false }
		var dialCount atomic.Int32
		rt.dial = func(context.Context, string, string, func(string, string, syscall.RawConn) error, bool) (net.Conn, error) {
			dialCount.Add(1)
			return nil, errors.New("should not dial")
		}
		_, _, err := dialWithRuntime(context.Background(), rt, "tcp", "203.0.113.10:22", DialOptions{
			Purpose:  EgressDirectSSH,
			Decision: DialEgressDecision{Mode: EgressBypassStrict},
		})
		if !errors.Is(err, ErrRouteUnavailable) || dialCount.Load() != 0 {
			t.Fatalf("got err=%v dials=%d, want ErrRouteUnavailable and 0 dials", err, dialCount.Load())
		}
	})

	t.Run("strict_proxy_tun_without_physical_default_fails_closed", func(t *testing.T) {
		rt := baseRT()
		rt.routingSnapshot = func() RoutingSnapshot { return noDefaultSnap }
		var dialCount atomic.Int32
		rt.dial = func(context.Context, string, string, func(string, string, syscall.RawConn) error, bool) (net.Conn, error) {
			dialCount.Add(1)
			return nil, errors.New("should not dial")
		}
		_, _, err := dialWithRuntime(context.Background(), rt, "tcp", "203.0.113.10:22", DialOptions{
			Purpose:  EgressDirectSSH,
			Decision: DialEgressDecision{Mode: EgressBypassStrict},
		})
		if !errors.Is(err, ErrRouteUnavailable) || dialCount.Load() != 0 {
			t.Fatalf("got err=%v dials=%d, want ErrRouteUnavailable and 0 dials", err, dialCount.Load())
		}
	})

	t.Run("strict_pinned_dial_failure_never_falls_back_to_unbound_dial", func(t *testing.T) {
		rt := baseRT()
		var pinnedDials, unboundDials atomic.Int32
		rt.bindControl = func(ifIdx int, strict bool, purpose EgressPurpose) func(string, string, syscall.RawConn) error {
			return func(string, string, syscall.RawConn) error {
				return RouteUnavailable(purpose, "setsockopt EPERM", syscall.EPERM)
			}
		}
		rt.dial = func(_ context.Context, _, _ string, ctrl func(string, string, syscall.RawConn) error, _ bool) (net.Conn, error) {
			if ctrl == nil {
				unboundDials.Add(1)
				return nil, errors.New("UNBOUND FALLBACK LEAKED TO TUN")
			}
			pinnedDials.Add(1)
			return nil, ctrl("tcp4", "203.0.113.10:22", nil)
		}
		_, _, err := dialWithRuntime(context.Background(), rt, "tcp", "203.0.113.10:22", DialOptions{
			Purpose:  EgressDirectSSH,
			Decision: DialEgressDecision{Mode: EgressBypassStrict},
		})
		if !errors.Is(err, ErrRouteUnavailable) {
			t.Fatalf("got err=%v, want ErrRouteUnavailable", err)
		}
		if pinnedDials.Load() != 1 || unboundDials.Load() != 0 {
			t.Fatalf("pinned=%d unbound=%d, want 1 pinned and 0 unbound fallback dials", pinnedDials.Load(), unboundDials.Load())
		}
	})

	t.Run("strict_rejects_literal_fake_ip", func(t *testing.T) {
		rt := baseRT()
		var dialCount atomic.Int32
		rt.dial = func(context.Context, string, string, func(string, string, syscall.RawConn) error, bool) (net.Conn, error) {
			dialCount.Add(1)
			return nil, errors.New("should not dial fake-IP")
		}
		_, _, err := dialWithRuntime(context.Background(), rt, "tcp", "198.18.2.75:22", DialOptions{
			Purpose:  EgressDirectSSH,
			Decision: DialEgressDecision{Mode: EgressBypassStrict},
		})
		if !errors.Is(err, ErrRouteUnavailable) || dialCount.Load() != 0 {
			t.Fatalf("literal Fake-IP in strict mode = (%v, dials=%d), want ErrRouteUnavailable and 0 dials", err, dialCount.Load())
		}
	})

	t.Run("best_effort_falls_back_to_os_on_pinned_failure", func(t *testing.T) {
		rt := baseRT()
		var pinnedDials, unboundDials atomic.Int32
		rt.bindControl = func(ifIdx int, strict bool, purpose EgressPurpose) func(string, string, syscall.RawConn) error {
			return func(string, string, syscall.RawConn) error { return nil }
		}
		rt.dial = func(_ context.Context, _, _ string, ctrl func(string, string, syscall.RawConn) error, _ bool) (net.Conn, error) {
			if ctrl != nil {
				pinnedDials.Add(1)
				return nil, errors.New("pinned firewall drop")
			}
			unboundDials.Add(1)
			c1, c2 := net.Pipe()
			_ = c2.Close()
			return c1, nil
		}
		conn, bound, err := dialWithRuntime(context.Background(), rt, "tcp", "203.0.113.10:22", DialOptions{
			Purpose:  EgressDirectSSH,
			Decision: DialEgressDecision{Mode: EgressBypassBestEffort},
		})
		if err != nil {
			t.Fatalf("best-effort fallback failed: %v", err)
		}
		_ = conn.Close()
		if bound.Pinned() || pinnedDials.Load() != 1 || unboundDials.Load() != 1 {
			t.Fatalf("best-effort bound=%+v pinned=%d unbound=%d, want unbound fallback", bound, pinnedDials.Load(), unboundDials.Load())
		}
	})

	t.Run("direct_os_never_binds_or_queries_bypass_dns", func(t *testing.T) {
		rt := baseRT()
		var dnsCalls, bindCalls atomic.Int32
		rt.systemLookupNetIP = func(context.Context, string, string) ([]netip.Addr, error) {
			dnsCalls.Add(1)
			return nil, errors.New("unexpected")
		}
		rt.bindControl = func(int, bool, EgressPurpose) func(string, string, syscall.RawConn) error {
			bindCalls.Add(1)
			return nil
		}
		rt.dial = func(_ context.Context, _, _ string, ctrl func(string, string, syscall.RawConn) error, _ bool) (net.Conn, error) {
			if ctrl != nil {
				t.Fatal("DirectOS must not attach bind control")
			}
			c1, c2 := net.Pipe()
			_ = c2.Close()
			return c1, nil
		}
		c, bound, err := dialWithRuntime(context.Background(), rt, "tcp", "ssh.example.test:22", DialOptions{
			Purpose:  EgressDirectSSH,
			Decision: DialEgressDecision{Mode: EgressDirectOS},
		})
		if err != nil {
			t.Fatalf("DirectOS dial failed: %v", err)
		}
		_ = c.Close()
		if bound.Pinned() || dnsCalls.Load() != 0 || bindCalls.Load() != 0 {
			t.Fatalf("DirectOS bound=%+v dnsCalls=%d bindCalls=%d, want 0", bound, dnsCalls.Load(), bindCalls.Load())
		}
	})
}

func TestStrictMeshUDPBindCheck(t *testing.T) {
	proxySnap, physIfaces := testProxyTUNSnapshot()
	if idx, needBind, err := StrictMeshUDPBindCheck(proxySnap, physIfaces, false); err != nil || !needBind || idx != 6 {
		t.Fatalf("proxy TUN + en0 = (%d, %t, %v), want (6, true, nil)", idx, needBind, err)
	}

	noDefault := RoutingSnapshot{
		v4: []routeEntry{{prefix: netip.MustParsePrefix("0.0.0.0/0"), iface: "utun4", virtual: true, classified: true}},
	}
	if _, _, err := StrictMeshUDPBindCheck(noDefault, physIfaces, false); !errors.Is(err, ErrRouteUnavailable) {
		t.Fatalf("proxy TUN without physical default = %v, want ErrRouteUnavailable", err)
	}

	empty := RoutingSnapshot{}
	if _, _, err := StrictMeshUDPBindCheck(empty, nil, false); !errors.Is(err, ErrRouteUnavailable) {
		t.Fatalf("empty routing snapshot without physical interfaces = %v, want ErrRouteUnavailable", err)
	}

	// Normal physical route without a broad proxy TUN still binds strictly to physical default en0
	// so narrow virtual routes or a later TUN activation cannot capture the shared UDP socket.
	noTUN := RoutingSnapshot{
		v4:    []routeEntry{{prefix: netip.MustParsePrefix("0.0.0.0/0"), iface: "en0", virtual: false, classified: true}},
		defV4: []string{"en0"},
	}
	if idx, needBind, err := StrictMeshUDPBindCheck(noTUN, physIfaces, false); err != nil || !needBind || idx != 6 {
		t.Fatalf("strict UDP on normal physical route = (%d, %t, %v), want (6, true, nil)", idx, needBind, err)
	}

	// Narrow virtual route only (10.0.0.0/8 -> utun2) + physical default en0 MUST bind to en0.
	narrowVirtual := RoutingSnapshot{
		v4: []routeEntry{
			{prefix: netip.MustParsePrefix("10.0.0.0/8"), iface: "utun2", virtual: true, classified: true},
			{prefix: netip.MustParsePrefix("0.0.0.0/0"), iface: "en0", virtual: false, classified: true},
		},
		defV4: []string{"en0"},
	}
	if idx, needBind, err := StrictMeshUDPBindCheck(narrowVirtual, physIfaces, false); err != nil || !needBind || idx != 6 {
		t.Fatalf("strict UDP with narrow virtual route = (%d, %t, %v), want (6, true, nil)", idx, needBind, err)
	}
}

func TestStrictDNSSkipsSystemResolverAndIsolatesModeCache(t *testing.T) {
	InvalidateCache()
	t.Cleanup(InvalidateCache)

	// Real local UDP DNS server returning 203.0.113.88.
	localDNS, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 0})
	if err != nil {
		t.Fatal(err)
	}
	defer localDNS.Close()
	var localHits atomic.Int32
	go func() {
		buf := make([]byte, 512)
		for {
			n, addr, err := localDNS.ReadFromUDP(buf)
			if err != nil {
				return
			}
			localHits.Add(1)
			if n >= 12 {
				_, _ = localDNS.WriteToUDP(buildMinimalDNSAResponse(buf[:n], [4]byte{203, 0, 113, 88}), addr)
			}
		}
	}()

	var sysHits, boundDNSCalls atomic.Int32
	rt := egressDialRuntime{
		supportsBind:       func() bool { return true },
		routingSnapshot:    func() RoutingSnapshot { s, _ := testProxyTUNSnapshot(); return s },
		physicalInterfaces: func() []physicalIfaceInfo { _, i := testProxyTUNSnapshot(); return i },
		systemLookupNetIP: func(context.Context, string, string) ([]netip.Addr, error) {
			sysHits.Add(1)
			// Real non-Fake-IP answer from an unbound OS/TUN resolver!
			return []netip.Addr{netip.MustParseAddr("198.51.100.10")}, nil
		},
		// Non-loopback local DNS server IP (passes getLocalNonFakeDNSServers filter and requires physical bind).
		localDNSServers:  func() []string { return []string{"203.0.113.53:53"} },
		publicDNSServers: func() []string { return nil },
		bindControl: func(ifIdx int, strict bool, purpose EgressPurpose) func(string, string, syscall.RawConn) error {
			return func(string, string, syscall.RawConn) error {
				if strict && purpose == EgressDNS && ifIdx == 6 {
					boundDNSCalls.Add(1)
				}
				return nil
			}
		},
		dial: func(ctx context.Context, network, _ string, ctrl func(string, string, syscall.RawConn) error, _ bool) (net.Conn, error) {
			if ctrl == nil {
				return nil, errors.New("strict DNS dialed without physical bind Control")
			}
			return prodPlainDial(ctx, network, localDNS.LocalAddr().String(), ctrl, false)
		},
	}

	// 1. Best-effort may use system resolver and populates best|local cache.
	bestAddrs, err := resolveHostWithRuntime(context.Background(), rt, "ip4", "strict-dns.example", EgressDirectSSH, DialEgressDecision{
		Mode: EgressBypassBestEffort,
	})
	if err != nil || len(bestAddrs) != 1 || bestAddrs[0] != netip.MustParseAddr("198.51.100.10") {
		t.Fatalf("best-effort DNS = (%v, %v), want [198.51.100.10]", bestAddrs, err)
	}
	if sysHits.Load() != 1 || localHits.Load() != 0 {
		t.Fatalf("best-effort hits: sys=%d local=%d, want 1/0", sysHits.Load(), localHits.Load())
	}

	// 2. Strict MUST skip systemLookupNetIP AND MUST NOT hit best|local cache!
	//    It must query non-loopback localDNS via production lookupViaPhysicalDNSServerWithRuntime with physical bind Control.
	strictAddrs, err := resolveHostWithRuntime(context.Background(), rt, "ip4", "strict-dns.example", EgressDirectSSH, DialEgressDecision{
		Mode:                   EgressBypassStrict,
		AllowPublicDNSFallback: false,
	})
	if err != nil || len(strictAddrs) != 1 || strictAddrs[0] != netip.MustParseAddr("203.0.113.88") {
		t.Fatalf("strict DNS = (%v, %v), want [203.0.113.88] from local physical DNS", strictAddrs, err)
	}
	if sysHits.Load() != 1 {
		t.Fatalf("strict DNS called systemLookupNetIP (%d total calls, want still 1)", sysHits.Load())
	}
	if localHits.Load() == 0 || boundDNSCalls.Load() == 0 {
		t.Fatalf("strict DNS did not query non-loopback local DNS via production physical-bind path (localHits=%d boundDNSCalls=%d)", localHits.Load(), boundDNSCalls.Load())
	}

	// 3. With no local DNS servers and AllowPublicDNSFallback=false, strict fails closed with 0 systemLookupNetIP calls.
	rt.localDNSServers = func() []string { return nil }
	_, err = resolveHostWithRuntime(context.Background(), rt, "ip4", "uncached-strict.example", EgressDirectSSH, DialEgressDecision{
		Mode:                   EgressBypassStrict,
		AllowPublicDNSFallback: false,
	})
	if !errors.Is(err, ErrRouteUnavailable) {
		t.Fatalf("strict DNS without local servers = %v, want ErrRouteUnavailable", err)
	}
	if sysHits.Load() != 1 {
		t.Fatalf("strict DNS leaked call to systemLookupNetIP (%d total calls, want 1)", sysHits.Load())
	}
}

func TestStrictRouteRejectsNarrowVirtualRoutesAndRequiresPhysicalBind(t *testing.T) {
	_, physIfaces := testProxyTUNSnapshot()

	// Narrow split-tunnel VPN route (10.0.0.0/8 -> utun2) alongside physical default en0.
	narrowWithPhys := RoutingSnapshot{
		v4: []routeEntry{
			{prefix: netip.MustParsePrefix("10.0.0.0/8"), iface: "utun2", virtual: true, classified: true},
			{prefix: netip.MustParsePrefix("0.0.0.0/0"), iface: "en0", virtual: false, classified: true},
		},
		defV4: []string{"en0"},
	}
	targetPrivate := netip.MustParseAddr("10.1.2.3")
	if decideBypassForRoute(narrowWithPhys.v4, targetPrivate) {
		t.Fatal("best-effort should preserve split-tunnel VPN exemption for 10.0.0.0/8")
	}
	if idx, needBind, err := resolveStrictPhysicalInterface(narrowWithPhys, physIfaces, nil, targetPrivate, EgressDirectSSH); err != nil || !needBind || idx != 6 {
		t.Fatalf("strict narrow virtual route with en0 = (%d, %t, %v), want (6, true, nil)", idx, needBind, err)
	}

	// Narrow Tailscale-style route (100.64.0.0/10 -> utun6) with ONLY virtual default (no physical default).
	narrowNoPhysDefault := RoutingSnapshot{
		v4: []routeEntry{
			{prefix: netip.MustParsePrefix("100.64.0.0/10"), iface: "utun6", virtual: true, classified: true},
			{prefix: netip.MustParsePrefix("0.0.0.0/0"), iface: "utun0", virtual: true, classified: true},
		},
		defV4: nil,
	}
	if _, _, err := resolveStrictPhysicalInterface(narrowNoPhysDefault, physIfaces, nil, netip.MustParseAddr("100.64.1.9"), EgressDirectSSH); !errors.Is(err, ErrRouteUnavailable) {
		t.Fatalf("strict narrow virtual route without physical default = %v, want ErrRouteUnavailable", err)
	}

	// Direct physical LAN subnet target (192.168.1.99 on en0) even when overlapped by a virtual route and no default.
	if idx, needBind, err := resolveStrictPhysicalInterface(narrowNoPhysDefault, physIfaces, nil, netip.MustParseAddr("192.168.1.99"), EgressDirectSSH); err != nil || !needBind || idx != 6 {
		t.Fatalf("strict direct physical LAN target = (%d, %t, %v), want (6, true, nil)", idx, needBind, err)
	}

	// Verify dialWithRuntime with narrow virtual route ALWAYS passes bindControl and NEVER dials unbound.
	var unboundDials, pinnedDials atomic.Int32
	rt := egressDialRuntime{
		supportsBind:       func() bool { return true },
		routingSnapshot:    func() RoutingSnapshot { return narrowWithPhys },
		physicalInterfaces: func() []physicalIfaceInfo { return physIfaces },
		bindControl: func(ifIdx int, strict bool, purpose EgressPurpose) func(string, string, syscall.RawConn) error {
			return func(string, string, syscall.RawConn) error { return nil }
		},
		dial: func(_ context.Context, _, _ string, ctrl func(string, string, syscall.RawConn) error, _ bool) (net.Conn, error) {
			if ctrl == nil {
				unboundDials.Add(1)
				return nil, errors.New("UNBOUND LEAK INTO NARROW UTUN")
			}
			pinnedDials.Add(1)
			c1, c2 := net.Pipe()
			_ = c2.Close()
			return c1, nil
		},
		boundForIndex: func(ifIdx int) Bound { return Bound{Index: ifIdx, Name: "en0"} },
		skipDNSCache:  true,
	}
	c, bound, err := dialWithRuntime(context.Background(), rt, "tcp4", "10.1.2.3:22", DialOptions{
		Purpose:  EgressDirectSSH,
		Decision: DialEgressDecision{Mode: EgressBypassStrict},
	})
	if err != nil {
		t.Fatalf("strict narrow-utun dial failed: %v", err)
	}
	_ = c.Close()
	if !bound.Pinned() || bound.Index != 6 || pinnedDials.Load() != 1 || unboundDials.Load() != 0 {
		t.Fatalf("strict narrow-utun bound=%+v pinned=%d unbound=%d, want bound=6/1/0", bound, pinnedDials.Load(), unboundDials.Load())
	}
}

func TestUnsupportedPlatformPreservesStrictIntent(t *testing.T) {
	// Unsupported platform (e.g. iOS, BypassTUNSupported=false) with StrictEgress=true MUST
	// preserve EgressBypassStrict instead of silently downgrading to EgressDirectOS.
	p := NewPolicyResolver(func() PolicySnapshot {
		return PolicySnapshot{
			BypassTUNSupported: false,
			DirectSSHBypass:    true,
			DirectSSHPerHost:   map[string]proto.BypassOverride{"srv-off": proto.BypassOff, "srv-on": proto.BypassOn},
			MeshBypass:         true,
			StrictEgress:       true,
		}
	})
	if dec := p.ResolveDialPolicy(EgressDirectSSH, "srv-global"); dec.Mode != EgressBypassStrict {
		t.Fatalf("unsupported platform global directSSH strict = %+v, want bypassStrict", dec)
	}
	if dec := p.ResolveDialPolicy(EgressDirectSSH, "srv-on"); dec.Mode != EgressBypassStrict {
		t.Fatalf("unsupported platform per-host directSSH strict = %+v, want bypassStrict", dec)
	}
	if dec := p.ResolveDialPolicy(EgressDirectSSH, "srv-off"); dec.Mode != EgressDirectOS {
		t.Fatalf("unsupported platform per-host off = %+v, want directOS", dec)
	}
	overridden := ApplyDirectSSHOverride(DialEgressDecision{Mode: EgressDirectOS}, false, true, proto.BypassOn)
	if overridden.Mode != EgressBypassStrict {
		t.Fatalf("unsupported platform per-request BypassOn strict = %+v, want bypassStrict", overridden)
	}
	for _, purpose := range []EgressPurpose{EgressMeshPeer, EgressCoordination, EgressRelayUDP, EgressRelayWSS, EgressSTUN, EgressDNS} {
		if dec := p.ResolveDialPolicy(purpose, ""); dec.Mode != EgressBypassStrict {
			t.Fatalf("unsupported platform mesh %s strict = %+v, want bypassStrict", purpose, dec)
		}
	}

	// Best-effort (StrictEgress=false) on unsupported platform still degrades cleanly to DirectOS.
	be := NewPolicyResolver(func() PolicySnapshot {
		return PolicySnapshot{
			BypassTUNSupported: false,
			DirectSSHBypass:    true,
			MeshBypass:         true,
			StrictEgress:       false,
		}
	})
	if dec := be.ResolveDialPolicy(EgressDirectSSH, "srv-1"); dec.Mode != EgressDirectOS {
		t.Fatalf("unsupported platform best-effort directSSH = %+v, want directOS", dec)
	}
	if dec := be.ResolveDialPolicy(EgressMeshPeer, ""); dec.Mode != EgressDirectOS {
		t.Fatalf("unsupported platform best-effort mesh = %+v, want directOS", dec)
	}
}

func TestStrictSubdomainLocalhostNeverUsesUnboundOSResolver(t *testing.T) {
	proxySnap, physIfaces := testProxyTUNSnapshot()
	var sysCalls, dialCalls atomic.Int32
	var dialedAddrs []string
	rt := egressDialRuntime{
		supportsBind:       func() bool { return true },
		routingSnapshot:    func() RoutingSnapshot { return proxySnap },
		physicalInterfaces: func() []physicalIfaceInfo { return physIfaces },
		systemLookupNetIP: func(context.Context, string, string) ([]netip.Addr, error) {
			sysCalls.Add(1)
			return []netip.Addr{netip.MustParseAddr("203.0.113.200")}, nil
		},
		localDNSServers:  func() []string { return nil },
		publicDNSServers: func() []string { return nil },
		dial: func(_ context.Context, _, addr string, ctrl func(string, string, syscall.RawConn) error, _ bool) (net.Conn, error) {
			dialCalls.Add(1)
			dialedAddrs = append(dialedAddrs, addr)
			c1, c2 := net.Pipe()
			_ = c2.Close()
			return c1, nil
		},
		boundForIndex: func(ifIdx int) Bound { return Bound{Index: ifIdx, Name: "en0"} },
		skipDNSCache:  true,
	}

	strictDec := DialEgressDecision{Mode: EgressBypassStrict, AllowPublicDNSFallback: false}

	// 1. "*.localhost" MUST NOT be treated as loopback under strict mode: zero OS DNS calls,
	//    zero unbound dials, fails closed with ErrRouteUnavailable!
	if _, _, err := dialWithRuntime(context.Background(), rt, "tcp4", "service.localhost:22", DialOptions{
		Purpose:  EgressDirectSSH,
		Decision: strictDec,
	}); !errors.Is(err, ErrRouteUnavailable) {
		t.Fatalf("strict TCP dial to service.localhost = %v, want ErrRouteUnavailable", err)
	}
	if _, err := resolveUDPAddrWithRuntime(context.Background(), rt, "udp4", "service.localhost:3478", EgressSTUN, strictDec); !errors.Is(err, ErrRouteUnavailable) {
		t.Fatalf("strict UDP resolve of service.localhost = %v, want ErrRouteUnavailable", err)
	}
	if sysCalls.Load() != 0 || dialCalls.Load() != 0 {
		t.Fatalf("service.localhost leaked to OS resolver or unbound dial: sys=%d dials=%d", sysCalls.Load(), dialCalls.Load())
	}

	// 2. Exact "localhost" resolves directly to literal 127.0.0.1 (never passes raw "localhost" to dialer/OS DNS).
	c, _, err := dialWithRuntime(context.Background(), rt, "tcp4", "localhost:22", DialOptions{
		Purpose:  EgressDirectSSH,
		Decision: strictDec,
	})
	if err != nil {
		t.Fatalf("strict TCP dial to exact localhost failed: %v", err)
	}
	_ = c.Close()
	if len(dialedAddrs) != 1 || dialedAddrs[0] != "127.0.0.1:22" || sysCalls.Load() != 0 {
		t.Fatalf("exact localhost dialed %v (sysCalls=%d), want [127.0.0.1:22] with 0 OS DNS calls", dialedAddrs, sysCalls.Load())
	}
	ua, err := resolveUDPAddrWithRuntime(context.Background(), rt, "udp4", "localhost:3478", EgressSTUN, strictDec)
	if err != nil || ua == nil || ua.String() != "127.0.0.1:3478" || sysCalls.Load() != 0 {
		t.Fatalf("exact localhost UDP resolve = (%v, %v, sys=%d), want 127.0.0.1:3478/0", ua, err, sysCalls.Load())
	}

	// 3. Non-loopback DNS server routed solely via virtual TUN fails strict physical resolution before any packet leaves.
	tunOnlySnap := RoutingSnapshot{
		v4: []routeEntry{{prefix: netip.MustParsePrefix("0.0.0.0/0"), iface: "utun0", virtual: true, classified: true}},
	}
	if _, _, err := resolveStrictPhysicalInterface(tunOnlySnap, physIfaces, nil, netip.MustParseAddr("192.0.2.53"), EgressDNS); !errors.Is(err, ErrRouteUnavailable) {
		t.Fatalf("strict DNS server on TUN-only snapshot = %v, want ErrRouteUnavailable", err)
	}

	// 4. Non-loopback hostname whose authorized physical DNS returns 127.0.0.1 / ::1 MUST be
	//    rejected under EgressBypassStrict with ErrRouteUnavailable and 0 TCP/UDP dials!
	loopbackDNS, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 0})
	if err != nil {
		t.Fatal(err)
	}
	defer loopbackDNS.Close()
	go func() {
		buf := make([]byte, 512)
		for {
			n, raddr, rerr := loopbackDNS.ReadFromUDP(buf)
			if rerr != nil {
				return
			}
			if n >= 12 {
				_, _ = loopbackDNS.WriteToUDP(buildMinimalDNSAResponse(buf[:n], [4]byte{127, 0, 0, 1}), raddr)
			}
		}
	}()
	var tcpDialAttempts atomic.Int32
	rebindRT := egressDialRuntime{
		supportsBind:       func() bool { return true },
		routingSnapshot:    func() RoutingSnapshot { return proxySnap },
		physicalInterfaces: func() []physicalIfaceInfo { return physIfaces },
		systemLookupNetIP:  func(context.Context, string, string) ([]netip.Addr, error) { return nil, errors.New("unused") },
		localDNSServers:    func() []string { return []string{"203.0.113.53:53"} },
		publicDNSServers:   func() []string { return nil },
		bindControl: func(int, bool, EgressPurpose) func(string, string, syscall.RawConn) error {
			return func(string, string, syscall.RawConn) error { return nil }
		},
		dial: func(ctx context.Context, network, _ string, ctrl func(string, string, syscall.RawConn) error, _ bool) (net.Conn, error) {
			if strings.HasPrefix(network, "udp") {
				return prodPlainDial(ctx, network, loopbackDNS.LocalAddr().String(), ctrl, false)
			}
			tcpDialAttempts.Add(1)
			return nil, errors.New("DNS-resolved loopback must never reach TCP dial in strict mode")
		},
		boundForIndex: func(ifIdx int) Bound { return Bound{Index: ifIdx, Name: "en0"} },
		skipDNSCache:  true,
	}
	if _, _, err := dialWithRuntime(context.Background(), rebindRT, "tcp4", "rebind.example.test:22", DialOptions{
		Purpose:  EgressDirectSSH,
		Decision: strictDec,
	}); !errors.Is(err, ErrRouteUnavailable) {
		t.Fatalf("strict TCP dial when DNS returns 127.0.0.1 = %v, want ErrRouteUnavailable", err)
	}
	if _, err := resolveUDPAddrWithRuntime(context.Background(), rebindRT, "udp4", "rebind.example.test:3478", EgressSTUN, strictDec); !errors.Is(err, ErrRouteUnavailable) {
		t.Fatalf("strict UDP resolve when DNS returns 127.0.0.1 = %v, want ErrRouteUnavailable", err)
	}
	// Also verify ::1 returned by a custom resolver is rejected under Strict mode for both TCP and UDP!
	v6RebindRT := rebindRT
	v6RebindRT.queryDNSServer = func(context.Context, string, string, string, bool, EgressPurpose) ([]netip.Addr, error) {
		return []netip.Addr{netip.MustParseAddr("::1")}, nil
	}
	if _, _, err := dialWithRuntime(context.Background(), v6RebindRT, "tcp6", "rebind-v6.example.test:22", DialOptions{
		Purpose:  EgressDirectSSH,
		Decision: strictDec,
	}); !errors.Is(err, ErrRouteUnavailable) {
		t.Fatalf("strict TCP6 dial when DNS returns ::1 = %v, want ErrRouteUnavailable", err)
	}
	if _, err := resolveUDPAddrWithRuntime(context.Background(), v6RebindRT, "udp6", "rebind-v6.example.test:3478", EgressSTUN, strictDec); !errors.Is(err, ErrRouteUnavailable) {
		t.Fatalf("strict UDP6 resolve when DNS returns ::1 = %v, want ErrRouteUnavailable", err)
	}
	if tcpDialAttempts.Load() != 0 {
		t.Fatalf("DNS-returned loopback IP leaked %d TCP dials in strict mode, want 0", tcpDialAttempts.Load())
	}
}

// TestObservableZeroPublicDNSLeakAndZeroTUNFallback uses real local UDP and TCP
// trap sockets to prove observable zero-packet isolation on the wire (ACC §6.2 #25).
func TestObservableZeroPublicDNSLeakAndZeroTUNFallback(t *testing.T) {
	// 1. Real UDP DNS trap server simulating an unauthorized public DNS server.
	dnsConn, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 0})
	if err != nil {
		t.Fatal(err)
	}
	defer dnsConn.Close()
	var dnsPackets atomic.Int32
	go func() {
		buf := make([]byte, 512)
		for {
			n, addr, err := dnsConn.ReadFromUDP(buf)
			if err != nil {
				return
			}
			dnsPackets.Add(1)
			if n >= 12 {
				resp := buildMinimalDNSAResponse(buf[:n], [4]byte{203, 0, 113, 99})
				_, _ = dnsConn.WriteToUDP(resp, addr)
			}
		}
	}()

	// 2. Real TCP trap listener representing an unbound OS/TUN fallback path.
	tcpTrap, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer tcpTrap.Close()
	var tcpAccepts atomic.Int32
	go func() {
		for {
			c, err := tcpTrap.Accept()
			if err != nil {
				return
			}
			tcpAccepts.Add(1)
			_ = c.Close()
		}
	}()

	proxySnap, physIfaces := testProxyTUNSnapshot()
	var failDNSBind atomic.Bool
	rt := egressDialRuntime{
		supportsBind:       func() bool { return true },
		routingSnapshot:    func() RoutingSnapshot { return proxySnap },
		physicalInterfaces: func() []physicalIfaceInfo { return physIfaces },
		systemLookupNetIP: func(context.Context, string, string) ([]netip.Addr, error) {
			return []netip.Addr{netip.MustParseAddr("198.18.0.99")}, nil
		},
		localDNSServers: func() []string { return nil },
		// Non-loopback public DNS IP routed through production lookupViaPhysicalDNSServerWithRuntime.
		publicDNSServers: func() []string { return []string{"203.0.113.53:53"} },
		bindControl: func(ifIdx int, strict bool, purpose EgressPurpose) func(string, string, syscall.RawConn) error {
			return func(string, string, syscall.RawConn) error {
				if purpose == EgressDNS {
					if failDNSBind.Load() {
						return RouteUnavailable(purpose, "simulated kernel IP_BOUND_IF EPERM on DNS", syscall.EPERM)
					}
					return nil
				}
				return RouteUnavailable(purpose, "simulated kernel IP_BOUND_IF EPERM on TCP", syscall.EPERM)
			}
		},
		dial: func(ctx context.Context, network, _ string, ctrl func(string, string, syscall.RawConn) error, sshTransport bool) (net.Conn, error) {
			if strings.HasPrefix(network, "udp") {
				return prodPlainDial(ctx, network, dnsConn.LocalAddr().String(), ctrl, false)
			}
			return prodPlainDial(ctx, network, tcpTrap.Addr().String(), ctrl, sshTransport)
		},
		boundForIndex: func(ifIdx int) Bound { return Bound{Index: ifIdx, Name: "en0"} },
		skipDNSCache:  true,
	}

	// 1. Default AllowPublicDNSFallback=false: ZERO packets reach the public DNS trap and ZERO TCP connections reach the trap.
	_, _, err = dialWithRuntime(context.Background(), rt, "tcp4", "secret-host.example:22", DialOptions{
		Purpose:  EgressDirectSSH,
		Decision: DialEgressDecision{Mode: EgressBypassStrict, AllowPublicDNSFallback: false},
	})
	if !errors.Is(err, ErrRouteUnavailable) {
		t.Fatalf("strict dial without public DNS fallback = %v, want ErrRouteUnavailable", err)
	}
	time.Sleep(40 * time.Millisecond)
	if dnsPackets.Load() != 0 || tcpAccepts.Load() != 0 {
		t.Fatalf("observable leak with public DNS disabled: dnsPackets=%d tcpAccepts=%d, want 0/0", dnsPackets.Load(), tcpAccepts.Load())
	}

	// 2. Opt-in AllowPublicDNSFallback=true with strict DNS physical bind failing (EPERM):
	//    production lookupViaPhysicalDNSServerWithRuntime aborts BEFORE UDP connect/send -> 0 DNS packets, 0 TCP accepts!
	failDNSBind.Store(true)
	_, _, err = dialWithRuntime(context.Background(), rt, "tcp4", "secret-host.example:22", DialOptions{
		Purpose:  EgressDirectSSH,
		Decision: DialEgressDecision{Mode: EgressBypassStrict, AllowPublicDNSFallback: true},
	})
	if !errors.Is(err, ErrRouteUnavailable) {
		t.Fatalf("strict dial with failing DNS bind control = %v, want ErrRouteUnavailable", err)
	}
	time.Sleep(40 * time.Millisecond)
	if dnsPackets.Load() != 0 || tcpAccepts.Load() != 0 {
		t.Fatalf("strict DNS bind failure leaked packets: dnsPackets=%d tcpAccepts=%d, want 0/0", dnsPackets.Load(), tcpAccepts.Load())
	}

	// 3. Opt-in AllowPublicDNSFallback=true with DNS physical bind succeeding and TCP physical bind failing:
	//    production lookupViaPhysicalDNSServerWithRuntime queries real UDP trap, strict TCP bind aborts BEFORE connect() -> 0 TCP accepts!
	failDNSBind.Store(false)
	_, _, err = dialWithRuntime(context.Background(), rt, "tcp4", "secret-host.example:22", DialOptions{
		Purpose:  EgressDirectSSH,
		Decision: DialEgressDecision{Mode: EgressBypassStrict, AllowPublicDNSFallback: true},
	})
	if !errors.Is(err, ErrRouteUnavailable) {
		t.Fatalf("strict dial with failing TCP bind control = %v, want ErrRouteUnavailable", err)
	}
	time.Sleep(40 * time.Millisecond)
	if dnsPackets.Load() == 0 {
		t.Fatal("expected opt-in public DNS resolver to receive real UDP query via production lookupViaPhysicalDNSServerWithRuntime")
	}
	if tcpAccepts.Load() != 0 {
		t.Fatalf("strict bind failure leaked %d TCP connections to unbound trap, want 0", tcpAccepts.Load())
	}
}

func buildMinimalDNSAResponse(req []byte, ip4 [4]byte) []byte {
	// Skip header (12 bytes) and question QNAME + QTYPE(2) + QCLASS(2).
	qEnd := 12
	for qEnd < len(req) && req[qEnd] != 0 {
		qEnd += int(req[qEnd]) + 1
	}
	if qEnd+5 > len(req) {
		return nil
	}
	qEnd += 5
	resp := make([]byte, 0, qEnd+16)
	resp = append(resp, req[:qEnd]...)
	resp[2] = 0x81                           // QR=1, RD=1
	resp[3] = 0x80                           // RA=1, NOERROR
	binary.BigEndian.PutUint16(resp[6:8], 1) // ANCOUNT=1
	// Answer: pointer to QNAME at offset 12, TYPE=A, CLASS=IN, TTL=60, RDLENGTH=4, RDATA=ip4
	resp = append(resp, 0xc0, 0x0c, 0x00, 0x01, 0x00, 0x01, 0x00, 0x00, 0x00, 0x3c, 0x00, 0x04)
	resp = append(resp, ip4[:]...)
	return resp
}
