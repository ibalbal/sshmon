package netd

import (
	"bufio"
	"bytes"
	"context"
	"encoding/hex"
	"errors"
	"net"
	"net/netip"
	"os"
	"runtime"
	"strings"
	"sync"
	"syscall"
	"time"

	"sshmon/mesh/conn/bypass"
)

// probeControl separates discovery cancellation from bounded convergence waiting on
// an already-sent create request. Sealing stops new discovery/create attempts immediately
// while giving any in-flight create up to convergenceWait to settle before teardown.
type probeControl struct {
	parentCtx       context.Context
	discoveryCtx    context.Context
	cancelDiscovery context.CancelFunc

	createCtx    context.Context
	cancelCreate context.CancelFunc

	convergenceWait time.Duration
	stopDiscHook    func() bool

	sealOnce  sync.Once
	sealedCh  chan struct{}
	mu        sync.Mutex
	sealed    bool
	convEnd   time.Time
	sealTimer *time.Timer
	stopped   bool
}

func newProbeControl(parent context.Context, probeTimeout, convergenceWait time.Duration) *probeControl {
	discCtx, cancelDisc := context.WithTimeout(parent, probeTimeout)
	createBudget := probeTimeout
	if convergenceWait > 0 {
		createBudget += convergenceWait
	}
	createCtx, cancelCreate := context.WithTimeout(context.Background(), createBudget)
	pc := &probeControl{
		parentCtx:       parent,
		discoveryCtx:    discCtx,
		cancelDiscovery: cancelDisc,
		createCtx:       createCtx,
		cancelCreate:    cancelCreate,
		convergenceWait: convergenceWait,
		sealedCh:        make(chan struct{}),
	}
	pc.stopDiscHook = context.AfterFunc(discCtx, pc.seal)
	return pc
}

func (pc *probeControl) seal() {
	pc.sealOnce.Do(func() {
		pc.cancelDiscovery()
		pc.mu.Lock()
		defer pc.mu.Unlock()
		pc.sealed = true
		now := time.Now()
		if pc.convergenceWait > 0 {
			pc.convEnd = now.Add(pc.convergenceWait)
			if dl, ok := pc.createCtx.Deadline(); ok && dl.Before(pc.convEnd) {
				pc.convEnd = dl
			}
		} else {
			pc.convEnd = now
		}
		close(pc.sealedCh)
		if pc.stopped {
			return
		}
		if pc.convergenceWait <= 0 {
			pc.cancelCreate()
			return
		}
		pc.sealTimer = time.AfterFunc(time.Until(pc.convEnd), pc.cancelCreate)
	})
}

func (pc *probeControl) convergenceDeadline() (time.Time, bool) {
	pc.mu.Lock()
	defer pc.mu.Unlock()
	if !pc.sealed {
		return time.Time{}, false
	}
	return pc.convEnd, true
}

func (pc *probeControl) cleanup() {
	if pc.stopDiscHook != nil {
		pc.stopDiscHook()
	}
	pc.mu.Lock()
	pc.stopped = true
	if pc.sealTimer != nil {
		pc.sealTimer.Stop()
		pc.sealTimer = nil
	}
	pc.mu.Unlock()
	pc.cancelDiscovery()
	pc.cancelCreate()
}

// mappingSlotKey canonically identifies the router table entry owned by a PortMapping.
// For UPnP, including verified router UDN prevents treating two different physical routers
// sharing 192.168.1.1 as the same slot, while canonicalUPnPURL normalizes numeric ports,
// default ports, scheme case, and strips #fragment to prevent alias self-deletion.
type mappingSlotKey struct {
	protocol             string
	localIP              netip.Addr
	gatewayIP            netip.Addr
	internalPort         uint16
	pcpNonce             [12]byte
	upnpControlCanonical string
	upnpService          string
	upnpDeviceUDN        string
	upnpSourceIP         netip.Addr
	upnpExternalPort     uint16
}

func slotKeyFor(m *PortMapping) mappingSlotKey {
	if m == nil {
		return mappingSlotKey{}
	}
	switch m.Protocol {
	case "upnp":
		return mappingSlotKey{
			protocol:             "upnp",
			upnpControlCanonical: canonicalUPnPURLString(m.upnpControl),
			upnpService:          m.upnpService,
			upnpDeviceUDN:        strings.ToLower(strings.TrimSpace(m.upnpDeviceUDN)),
			upnpSourceIP:         m.upnpSourceIP.Unmap(),
			upnpExternalPort:     m.ExternalAddr.Port(),
		}
	case "pcp":
		return mappingSlotKey{
			protocol:     "pcp",
			localIP:      m.localIP.Unmap(),
			gatewayIP:    m.gatewayIP.Unmap(),
			internalPort: m.InternalPort,
			pcpNonce:     m.pcpNonce,
		}
	case "natpmp":
		return mappingSlotKey{
			protocol:     "natpmp",
			localIP:      m.localIP.Unmap(),
			gatewayIP:    m.gatewayIP.Unmap(),
			internalPort: m.InternalPort,
		}
	default:
		return mappingSlotKey{
			protocol:         m.Protocol,
			localIP:          m.localIP.Unmap(),
			internalPort:     m.InternalPort,
			upnpExternalPort: m.ExternalAddr.Port(),
		}
	}
}

func sameDeleteSlot(a, b *PortMapping) bool {
	if a == nil || b == nil {
		return false
	}
	return slotKeyFor(a) == slotKeyFor(b)
}

func (pm *PortMapper) resolveGatewayAndLocalIP() (netip.Addr, netip.Addr) {
	pm.mu.RLock()
	gwOvr := pm.gatewayOverride
	ipOvr := pm.localIPOverride
	pm.mu.RUnlock()

	gw := gwOvr
	if !gw.IsValid() {
		gw = discoverDefaultGatewayIPv4()
	}
	localIP := ipOvr
	if !localIP.IsValid() {
		localIP = discoverPreferredLocalIPv4(gw)
	}
	return gw, localIP
}

func (pm *PortMapper) effectiveGatewayPort() int {
	pm.mu.RLock()
	port := pm.gatewayPort
	pm.mu.RUnlock()
	if port <= 0 {
		return natPMPPort
	}
	return port
}

func (pm *PortMapper) effectiveCleanupBudget() time.Duration {
	pm.mu.RLock()
	b := pm.cleanupBudget
	pm.mu.RUnlock()
	if b <= 0 {
		return defaultPortMapCleanupBudget
	}
	return b
}

func boundedDeadline(ctx context.Context, step time.Duration) time.Time {
	deadline := time.Now().Add(step)
	if dl, ok := ctx.Deadline(); ok && dl.Before(deadline) {
		return dl
	}
	return deadline
}

func (pm *PortMapper) dialUDP(localIP, gatewayIP netip.Addr) (net.Conn, error) {
	port := pm.effectiveGatewayPort()
	pm.mu.RLock()
	fn := pm.dialUDPFunc
	pm.mu.RUnlock()
	if fn != nil {
		return fn(localIP, gatewayIP, port)
	}
	if !localIP.IsValid() || !localIP.Is4() {
		return nil, errors.New("valid local ipv4 required for udp port mapping")
	}
	laddr := &net.UDPAddr{IP: localIP.AsSlice(), Port: 0}
	raddr := &net.UDPAddr{IP: gatewayIP.AsSlice(), Port: port}
	return net.DialUDP("udp4", laddr, raddr)
}

func isDefiniteUDPUnreachable(err error) bool {
	return errors.Is(err, syscall.ECONNREFUSED)
}

func isCGNATIPv4(ip netip.Addr) bool {
	if !ip.Is4() {
		return false
	}
	b := ip.As4()
	return b[0] == 100 && (b[1]&0xC0) == 64
}

func isGlobalRoutableIPv4(ip netip.Addr) bool {
	ip = ip.Unmap()
	if !ip.Is4() || !ip.IsValid() {
		return false
	}
	return !ip.IsPrivate() && !ip.IsLoopback() && !ip.IsLinkLocalUnicast() && !ip.IsUnspecified() && !ip.IsMulticast() && !isCGNATIPv4(ip)
}

func discoverPreferredLocalIPv4(gw netip.Addr) netip.Addr {
	target := "192.0.2.1:53"
	if gw.IsValid() {
		target = net.JoinHostPort(gw.String(), "53")
	}
	c, err := net.DialTimeout("udp4", target, 200*time.Millisecond)
	if err == nil {
		defer c.Close()
		if ua, ok := c.LocalAddr().(*net.UDPAddr); ok {
			if addr, ok2 := netip.AddrFromSlice(ua.IP); ok2 {
				return addr.Unmap()
			}
		}
	}
	cands, _, _ := DiscoverLocalInterfaces(1)
	for _, ep := range cands {
		if ep.Kind == "lan" {
			if ap, err := netip.ParseAddrPort(ep.Addr); err == nil && ap.Addr().Is4() {
				return ap.Addr()
			}
		}
	}
	return netip.Addr{}
}

func discoverDefaultGatewayIPv4() netip.Addr {
	switch runtime.GOOS {
	case "linux":
		if gw := discoverGatewayLinux(); gw.IsValid() {
			return gw
		}
	case "darwin":
		if gw := discoverGatewayDarwin(); gw.IsValid() {
			return gw
		}
	}
	if local := discoverPreferredLocalIPv4(netip.Addr{}); local.Is4() && local.IsPrivate() {
		b := local.As4()
		b[3] = 1
		return netip.AddrFrom4(b)
	}
	return netip.Addr{}
}

func discoverGatewayLinux() netip.Addr {
	raw, err := os.ReadFile("/proc/net/route")
	if err != nil {
		return netip.Addr{}
	}
	scanner := bufio.NewScanner(bytes.NewReader(raw))
	first := true
	for scanner.Scan() {
		if first {
			first = false
			continue
		}
		fields := strings.Fields(scanner.Text())
		if len(fields) < 3 || fields[1] != "00000000" || len(fields[2]) != 8 {
			continue
		}
		b, err := hex.DecodeString(fields[2])
		if err != nil || len(b) != 4 {
			continue
		}
		ip := netip.AddrFrom4([4]byte{b[3], b[2], b[1], b[0]})
		if ip.IsValid() && !ip.IsUnspecified() {
			return ip
		}
	}
	return netip.Addr{}
}

func discoverGatewayDarwin() netip.Addr {
	return bypass.DefaultGatewayIPv4()
}
