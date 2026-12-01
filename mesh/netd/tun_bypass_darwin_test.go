//go:build darwin && !ios

package netd

import (
	"context"
	"encoding/binary"
	"io"
	"net"
	"net/netip"
	"syscall"
	"testing"
	"time"
)

func TestDarwinSandboxPhysicalBindAndSysctlRouting(t *testing.T) {
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("listen loopback: %v", err)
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

	prevFn := darwinSandboxCheckFn
	prevInProc := IsInProcessSandboxMode()
	darwinSandboxCheckFn = func() bool { return true }
	SetInProcessSandboxMode(true)
	InvalidateTUNBypassCache()
	defer func() {
		darwinSandboxCheckFn = prevFn
		SetInProcessSandboxMode(prevInProc)
		InvalidateTUNBypassCache()
	}()

	if !supportsPhysicalInterfaceBind() {
		t.Fatal("expected supportsPhysicalInterfaceBind() == true under macOS App Sandbox until kernel EPERM/EACCES")
	}
	if ctrl := makeBindInterfaceControl(6); ctrl == nil {
		t.Fatal("expected non-nil IP_BOUND_IF bind control under macOS App Sandbox")
	}
	snap := readRoutingSnapshot()
	if len(snap.v4) == 0 && len(snap.v6) == 0 {
		t.Fatalf("expected non-empty in-process BSD sysctl routing snapshot under sandbox, got %+v", snap)
	}

	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	conn, err := DialDirectBypassTUN(ctx, ln.Addr().String())
	if err != nil {
		t.Fatalf("DialDirectBypassTUN sandbox connect failed: %v", err)
	}
	defer conn.Close()

	want := "sandbox-direct-ok"
	if _, err := conn.Write([]byte(want)); err != nil {
		t.Fatalf("write: %v", err)
	}
	buf := make([]byte, len(want))
	if _, err := io.ReadFull(conn, buf); err != nil {
		t.Fatalf("read: %v", err)
	}
	if string(buf) != want {
		t.Fatalf("echo mismatch: got %q want %q", string(buf), want)
	}

	// Verify runtime EPERM/EACCES rejection dynamically falls back and cache invalidation resets it.
	darwinBindRejected.Store(true)
	if supportsPhysicalInterfaceBind() {
		t.Fatal("expected supportsPhysicalInterfaceBind() == false after darwinBindRejected")
	}
	if ctrl := makeBindInterfaceControl(6); ctrl != nil {
		t.Fatal("expected nil bind control after darwinBindRejected")
	}
	InvalidateTUNBypassCache()
	if !supportsPhysicalInterfaceBind() {
		t.Fatal("expected InvalidateTUNBypassCache to reset darwinBindRejected")
	}
}

func appendDarwinRouteMsg(rib []byte, msgType byte, ifIndex uint16, flags uint32, addrsMask uint32, sockaddrs ...[]byte) []byte {
	var body []byte
	for _, sa := range sockaddrs {
		paddedLen := darwinRoundup4(len(sa))
		chunk := make([]byte, paddedLen)
		copy(chunk, sa)
		body = append(body, chunk...)
	}
	totalLen := darwinRtMsghdrLen + len(body)
	hdr := make([]byte, darwinRtMsghdrLen)
	binary.NativeEndian.PutUint16(hdr[0:2], uint16(totalLen))
	hdr[2] = darwinRTMVersion
	hdr[3] = msgType
	binary.NativeEndian.PutUint16(hdr[4:6], ifIndex)
	binary.NativeEndian.PutUint32(hdr[8:12], flags)
	binary.NativeEndian.PutUint32(hdr[12:16], addrsMask)
	rib = append(rib, hdr...)
	rib = append(rib, body...)
	return rib
}

func makeDarwinSockaddrIn4(ip [4]byte) []byte {
	b := make([]byte, 16)
	b[0] = 16
	b[1] = syscall.AF_INET
	copy(b[4:8], ip[:])
	return b
}

func makeDarwinSockaddrIn6(ip [16]byte) []byte {
	b := make([]byte, 28)
	b[0] = 28
	b[1] = syscall.AF_INET6
	copy(b[8:24], ip[:])
	return b
}

func makeDarwinCompressedMask4(maskBytes ...byte) []byte {
	if len(maskBytes) == 0 {
		return []byte{0} // sa_len == 0 -> /0
	}
	b := make([]byte, 4+len(maskBytes))
	b[0] = byte(len(b))
	b[1] = syscall.AF_INET
	copy(b[4:], maskBytes)
	return b
}

func makeDarwinCompressedMask6(maskBytes ...byte) []byte {
	if len(maskBytes) == 0 {
		return []byte{0}
	}
	b := make([]byte, 8+len(maskBytes))
	b[0] = byte(len(b))
	b[1] = syscall.AF_INET6
	copy(b[8:], maskBytes)
	return b
}

func TestParseDarwinRouteRIBAndGateway(t *testing.T) {
	ifNames := map[int]string{
		4:  "en0",
		5:  "en1",
		12: "utun4",
	}

	const (
		maskDstGwNetmask = (1 << darwinRTAXDst) | (1 << darwinRTAXGateway) | (1 << darwinRTAXNetmask)
		maskDstNetmask   = (1 << darwinRTAXDst) | (1 << darwinRTAXNetmask)
		maskDstOnly      = (1 << darwinRTAXDst)
	)

	var rib []byte
	// 1. Unscoped IPv4 default hijacked by utun4 (Clash/Surge TUN)
	rib = appendDarwinRouteMsg(rib, darwinRTMGet2, 12, darwinRTFUp, maskDstGwNetmask,
		makeDarwinSockaddrIn4([4]byte{0, 0, 0, 0}),
		makeDarwinSockaddrIn4([4]byte{198, 18, 0, 1}),
		makeDarwinCompressedMask4(), // /0
	)
	// 2. Interface-scoped (RTF_IFSCOPE) IPv4 physical default on en0 with router gateway 192.168.1.1
	rib = appendDarwinRouteMsg(rib, darwinRTMGet2, 4, darwinRTFUp|darwinRTFIfScope, maskDstGwNetmask,
		makeDarwinSockaddrIn4([4]byte{0, 0, 0, 0}),
		makeDarwinSockaddrIn4([4]byte{192, 168, 1, 1}),
		makeDarwinCompressedMask4(), // /0
	)
	// 3. Compressed /15 Fake-IP route (198.18.0.0/15) on utun4 (sa_len=6 -> [255, 254])
	rib = appendDarwinRouteMsg(rib, darwinRTMGet2, 12, darwinRTFUp, maskDstNetmask,
		makeDarwinSockaddrIn4([4]byte{198, 18, 0, 0}),
		makeDarwinCompressedMask4(0xff, 0xfe),
	)
	// 4. Compressed /8 route (10.0.0.0/8) on en0 (sa_len=5 -> [255])
	rib = appendDarwinRouteMsg(rib, darwinRTMGet2, 4, darwinRTFUp, maskDstNetmask,
		makeDarwinSockaddrIn4([4]byte{10, 0, 0, 0}),
		makeDarwinCompressedMask4(0xff),
	)
	// 5. Host /32 route without netmask sockaddr on en0
	rib = appendDarwinRouteMsg(rib, darwinRTMGet2, 4, darwinRTFUp|darwinRTFHost, maskDstOnly,
		makeDarwinSockaddrIn4([4]byte{172, 16, 5, 9}),
	)
	// 6. Ignored routes: RTF_WASCLONED, RTF_REJECT, RTF_BLACKHOLE, !RTF_UP
	rib = appendDarwinRouteMsg(rib, darwinRTMGet2, 4, darwinRTFUp|darwinRTFCloned|darwinRTFHost, maskDstOnly,
		makeDarwinSockaddrIn4([4]byte{8, 8, 8, 8}),
	)
	rib = appendDarwinRouteMsg(rib, darwinRTMGet2, 4, darwinRTFUp|darwinRTFReject|darwinRTFHost, maskDstOnly,
		makeDarwinSockaddrIn4([4]byte{1, 1, 1, 1}),
	)
	rib = appendDarwinRouteMsg(rib, darwinRTMGet2, 4, darwinRTFUp|darwinRTFBlackhol|darwinRTFHost, maskDstOnly,
		makeDarwinSockaddrIn4([4]byte{9, 9, 9, 9}),
	)
	// 7. IPv6 unscoped default on utun4 + scoped physical default on en0 + compressed /32 route on en0
	rib = appendDarwinRouteMsg(rib, darwinRTMGet2, 12, darwinRTFUp, maskDstNetmask,
		makeDarwinSockaddrIn6([16]byte{}),
		makeDarwinCompressedMask6(),
	)
	rib = appendDarwinRouteMsg(rib, darwinRTMGet2, 4, darwinRTFUp|darwinRTFIfScope, maskDstNetmask,
		makeDarwinSockaddrIn6([16]byte{}),
		makeDarwinCompressedMask6(),
	)
	rib = appendDarwinRouteMsg(rib, darwinRTMGet2, 4, darwinRTFUp, maskDstNetmask,
		makeDarwinSockaddrIn6([16]byte{0x20, 0x01, 0x0d, 0xb8}),
		makeDarwinCompressedMask6(0xff, 0xff, 0xff, 0xff),
	)

	snap, gw := parseDarwinRouteRIB(rib, ifNames)

	if gw != netip.MustParseAddr("192.168.1.1") {
		t.Fatalf("expected physical gateway 192.168.1.1 from RTF_IFSCOPE en0 default, got %v", gw)
	}
	if len(snap.defV4) != 1 || snap.defV4[0] != "en0" {
		t.Fatalf("expected defV4=[en0], got %v", snap.defV4)
	}
	if len(snap.defV6) != 1 || snap.defV6[0] != "en0" {
		t.Fatalf("expected defV6=[en0], got %v", snap.defV6)
	}

	// Verify longest-prefix selection on unscoped routes (scoped routes must not leak into snap.v4/v6)
	best, ok := lookupRoute(snap.v4, netip.MustParseAddr("1.2.3.4"))
	if !ok || best.iface != "utun4" || !best.virtual {
		t.Fatalf("expected 1.2.3.4 to match utun4 default, got ok=%v best=%+v", ok, best)
	}
	if !shouldBypassForSnapshot(snap, netip.MustParseAddr("1.2.3.4")) {
		t.Fatal("expected WAN IP 1.2.3.4 to trigger proxy TUN bypass when utun4 owns default and en0 has RTF_IFSCOPE default")
	}
	best, ok = lookupRoute(snap.v4, netip.MustParseAddr("198.18.42.7"))
	if !ok || best.iface != "utun4" || best.prefix != netip.MustParsePrefix("198.18.0.0/15") {
		t.Fatalf("expected 198.18.42.7 to match 198.18.0.0/15 on utun4, got ok=%v best=%+v", ok, best)
	}
	best, ok = lookupRoute(snap.v4, netip.MustParseAddr("10.20.30.40"))
	if !ok || best.iface != "en0" || best.prefix != netip.MustParsePrefix("10.0.0.0/8") {
		t.Fatalf("expected 10.20.30.40 to match 10.0.0.0/8 on en0, got ok=%v best=%+v", ok, best)
	}
	if shouldBypassForSnapshot(snap, netip.MustParseAddr("10.20.30.40")) {
		t.Fatal("expected physical LAN route 10.20.30.40 on en0 not to need TUN bypass")
	}
	best, ok = lookupRoute(snap.v4, netip.MustParseAddr("172.16.5.9"))
	if !ok || best.iface != "en0" || best.prefix != netip.MustParsePrefix("172.16.5.9/32") {
		t.Fatalf("expected 172.16.5.9 to match /32 host route on en0, got ok=%v best=%+v", ok, best)
	}
	// Cloned/Reject/Blackhole routes must NOT have been inserted (8.8.8.8 falls back to utun4 /0).
	best, ok = lookupRoute(snap.v4, netip.MustParseAddr("8.8.8.8"))
	if !ok || best.prefix.Bits() != 0 {
		t.Fatalf("expected cloned 8.8.8.8 route to be ignored, got ok=%v best=%+v", ok, best)
	}
	best6, ok6 := lookupRoute(snap.v6, netip.MustParseAddr("2001:db8::1"))
	if !ok6 || best6.iface != "en0" || best6.prefix != netip.MustParsePrefix("2001:db8::/32") {
		t.Fatalf("expected 2001:db8::1 to match 2001:db8::/32 on en0, got ok=%v best=%+v", ok6, best6)
	}

	// Verify unscoped physical default ranks ahead of scoped physical default when both exist.
	var rib2 []byte
	rib2 = appendDarwinRouteMsg(rib2, darwinRTMGet2, 5, darwinRTFUp|darwinRTFIfScope, maskDstGwNetmask,
		makeDarwinSockaddrIn4([4]byte{0, 0, 0, 0}),
		makeDarwinSockaddrIn4([4]byte{192, 168, 2, 1}),
		makeDarwinCompressedMask4(),
	)
	rib2 = appendDarwinRouteMsg(rib2, darwinRTMGet2, 4, darwinRTFUp, maskDstGwNetmask,
		makeDarwinSockaddrIn4([4]byte{0, 0, 0, 0}),
		makeDarwinSockaddrIn4([4]byte{192, 168, 1, 1}),
		makeDarwinCompressedMask4(),
	)
	snap2, gw2 := parseDarwinRouteRIB(rib2, ifNames)
	if gw2 != netip.MustParseAddr("192.168.1.1") {
		t.Fatalf("expected unscoped physical gateway 192.168.1.1 to beat scoped 192.168.2.1, got %v", gw2)
	}
	if len(snap2.defV4) != 2 || snap2.defV4[0] != "en0" || snap2.defV4[1] != "en1" {
		t.Fatalf("expected defV4=[en0 en1], got %v", snap2.defV4)
	}
}

func TestDiscoverDarwinSysctlDefaultGatewayIPv4(t *testing.T) {
	gw := discoverDarwinSysctlDefaultGatewayIPv4()
	if gw.IsValid() {
		if !gw.Is4() || gw.IsLoopback() || gw.IsUnspecified() {
			t.Fatalf("unexpected gateway address from BSD sysctl: %v", gw)
		}
	}
}
