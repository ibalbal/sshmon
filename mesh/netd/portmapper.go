package netd

import (
	"bufio"
	"bytes"
	"context"
	"crypto/rand"
	"encoding/binary"
	"encoding/hex"
	"encoding/xml"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/netip"
	"net/url"
	"os"
	"os/exec"
	"runtime"
	"strings"
	"sync"
	"time"
)

const (
	defaultPortMapLeaseSeconds = 1800 // 30 minutes
	portMapRenewInterval       = 14 * time.Minute
	natPMPPort                 = 5351
	ssdpMulticastAddr          = "239.255.255.250:1900"
)

// PortMapping describes an active router port forwarding lease created via PCP, NAT-PMP, or UPnP IGD.
type PortMapping struct {
	Protocol     string         // "pcp", "natpmp", "upnp"
	ExternalAddr netip.AddrPort // Public/WAN IP:Port reported by router
	InternalPort uint16
	LeaseSeconds uint32
	ObtainedAt   time.Time
	IsGlobalIP   bool // true if ExternalAddr.Addr() is a globally routable IP (not RFC1918 / CGNAT)

	// Protocol-specific teardown metadata
	gatewayIP   netip.Addr
	pcpNonce    [12]byte
	upnpControl string
	upnpService string
	localIP     netip.Addr
}

// PortMapper manages automatic client-side router UDP port forwarding via PCP, NAT-PMP, and UPnP IGD
// using pure Go standard library (zero external dependencies).
type PortMapper struct {
	localPort  uint16
	httpClient *http.Client

	mu      sync.RWMutex
	enabled bool
	mapping *PortMapping
	lastErr string

	// Optional test hooks for deterministic unit tests without a physical router
	gatewayOverride   netip.Addr
	gatewayPort       int // defaults to 5351
	ssdpTargetOverride string
	localIPOverride   netip.Addr
}

func NewPortMapper(localPort int, enabled bool) *PortMapper {
	return &PortMapper{
		localPort:   uint16(localPort),
		enabled:     enabled,
		gatewayPort: natPMPPort,
		httpClient:  &http.Client{Timeout: 1800 * time.Millisecond},
	}
}

func (pm *PortMapper) SetEnabled(enabled bool) {
	pm.mu.Lock()
	wasEnabled := pm.enabled
	pm.enabled = enabled
	var prev *PortMapping
	if !enabled && pm.mapping != nil {
		prev = pm.mapping
		pm.mapping = nil
		pm.lastErr = ""
	}
	pm.mu.Unlock()
	if wasEnabled && !enabled && prev != nil {
		ctx, cancel := context.WithTimeout(context.Background(), 1200*time.Millisecond)
		pm.deleteMapping(ctx, prev)
		cancel()
	}
}

func (pm *PortMapper) IsEnabled() bool {
	pm.mu.RLock()
	defer pm.mu.RUnlock()
	return pm.enabled
}

func (pm *PortMapper) CurrentMapping() (PortMapping, bool) {
	pm.mu.RLock()
	defer pm.mu.RUnlock()
	if pm.mapping == nil {
		return PortMapping{}, false
	}
	return *pm.mapping, true
}

func (pm *PortMapper) StatusString() string {
	pm.mu.RLock()
	defer pm.mu.RUnlock()
	if !pm.enabled {
		return "disabled"
	}
	if pm.mapping != nil {
		if pm.mapping.IsGlobalIP {
			return fmt.Sprintf("%s: %s", pm.mapping.Protocol, pm.mapping.ExternalAddr.String())
		}
		return fmt.Sprintf("%s: %s (double-nat)", pm.mapping.Protocol, pm.mapping.ExternalAddr.String())
	}
	if pm.lastErr != "" {
		return "unavailable"
	}
	return "probing"
}

func (pm *PortMapper) Close() {
	pm.mu.Lock()
	prev := pm.mapping
	pm.mapping = nil
	pm.mu.Unlock()
	if prev != nil {
		ctx, cancel := context.WithTimeout(context.Background(), 1200*time.Millisecond)
		pm.deleteMapping(ctx, prev)
		cancel()
	}
}

// ProbeAndMap attempts PCP -> NAT-PMP -> UPnP IGD to forward UDP localPort on the LAN gateway router.
func (pm *PortMapper) ProbeAndMap(ctx context.Context) (PortMapping, error) {
	if !pm.IsEnabled() {
		return PortMapping{}, errors.New("port mapping disabled")
	}
	if pm.localPort == 0 {
		return PortMapping{}, errors.New("local udp port is 0")
	}

	probeCtx, cancel := context.WithTimeout(ctx, 1800*time.Millisecond)
	defer cancel()

	gw, localIP := pm.resolveGatewayAndLocalIP()

	// 1. Fast binary protocols (PCP -> NAT-PMP) against default gateway UDP 5351 (< 150ms on LAN)
	if gw.IsValid() {
		if m, err := pm.mapPCP(probeCtx, gw, localIP); err == nil {
			pm.storeMapping(&m, "")
			return m, nil
		}
		if m, err := pm.mapNATPMP(probeCtx, gw, localIP); err == nil {
			pm.storeMapping(&m, "")
			return m, nil
		}
	}

	// 2. UPnP IGD (SSDP M-SEARCH + SOAP WANIPConnection / WANPPPConnection)
	if m, err := pm.mapUPnP(probeCtx, localIP); err == nil {
		pm.storeMapping(&m, "")
		return m, nil
	} else {
		pm.storeMapping(nil, err.Error())
		return PortMapping{}, err
	}
}

func (pm *PortMapper) storeMapping(m *PortMapping, errStr string) {
	pm.mu.Lock()
	pm.mapping = m
	pm.lastErr = errStr
	pm.mu.Unlock()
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

func isCGNATIPv4(ip netip.Addr) bool {
	if !ip.Is4() {
		return false
	}
	b := ip.As4()
	// RFC 6598 Shared Address Space: 100.64.0.0/10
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
	// Heuristic fallback: derive .1 of preferred LAN IPv4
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
		if len(fields) < 3 {
			continue
		}
		if fields[1] != "00000000" {
			continue
		}
		gwHex := fields[2]
		if len(gwHex) != 8 {
			continue
		}
		b, err := hex.DecodeString(gwHex)
		if err != nil || len(b) != 4 {
			continue
		}
		// /proc/net/route stores IPv4 in host byte order (little-endian on x86_64/arm64)
		ip := netip.AddrFrom4([4]byte{b[3], b[2], b[1], b[0]})
		if ip.IsValid() && !ip.IsUnspecified() {
			return ip
		}
	}
	return netip.Addr{}
}

func discoverGatewayDarwin() netip.Addr {
	if IsInProcessSandboxMode() || strings.TrimSpace(os.Getenv("APP_SANDBOX_CONTAINER_ID")) != "" {
		return netip.Addr{}
	}
	ctx, cancel := context.WithTimeout(context.Background(), 400*time.Millisecond)
	defer cancel()
	out, err := exec.CommandContext(ctx, "/sbin/route", "-n", "get", "default").Output()
	if err != nil {
		return netip.Addr{}
	}
	for _, line := range strings.Split(string(out), "\n") {
		trimmed := strings.TrimSpace(line)
		if strings.HasPrefix(trimmed, "gateway:") {
			gwStr := strings.TrimSpace(strings.TrimPrefix(trimmed, "gateway:"))
			if ip, err := netip.ParseAddr(gwStr); err == nil && ip.Is4() {
				return ip
			}
		}
	}
	return netip.Addr{}
}

// ============================================================================
// RFC 6887 PCP (Port Control Protocol)
// ============================================================================

func buildPCPMapRequest(clientIP netip.Addr, nonce [12]byte, internalPort, externalPort uint16, lifetimeSec uint32) []byte {
	req := make([]byte, 60)
	req[0] = 2 // PCP version 2
	req[1] = 1 // Opcode MAP (1), R=0
	binary.BigEndian.PutUint32(req[4:8], lifetimeSec)
	if clientIP.IsValid() {
		ip16 := clientIP.As16()
		copy(req[8:24], ip16[:])
	}
	copy(req[24:36], nonce[:])
	req[36] = 17 // UDP
	binary.BigEndian.PutUint16(req[40:42], internalPort)
	binary.BigEndian.PutUint16(req[42:44], externalPort)
	// Suggested external IP left as ::ffff:0.0.0.0
	req[54] = 0xff
	req[55] = 0xff
	return req
}

func parsePCPMapResponse(resp []byte, expectedNonce [12]byte) (netip.AddrPort, uint32, error) {
	if len(resp) < 60 {
		return netip.AddrPort{}, 0, errors.New("pcp response too short")
	}
	if resp[0] != 2 || resp[1] != 0x81 {
		return netip.AddrPort{}, 0, fmt.Errorf("unexpected pcp header ver=%d op=0x%02x", resp[0], resp[1])
	}
	if resp[3] != 0 {
		return netip.AddrPort{}, 0, fmt.Errorf("pcp result error code %d", resp[3])
	}
	if !bytes.Equal(resp[24:36], expectedNonce[:]) {
		return netip.AddrPort{}, 0, errors.New("pcp nonce mismatch")
	}
	lifetime := binary.BigEndian.Uint32(resp[4:8])
	extPort := binary.BigEndian.Uint16(resp[42:44])
	var ip16 [16]byte
	copy(ip16[:], resp[44:60])
	extIP := netip.AddrFrom16(ip16).Unmap()
	if !extIP.IsValid() || extPort == 0 {
		return netip.AddrPort{}, 0, errors.New("pcp returned invalid external address")
	}
	return netip.AddrPortFrom(extIP, extPort), lifetime, nil
}

func (pm *PortMapper) mapPCP(ctx context.Context, gw, localIP netip.Addr) (PortMapping, error) {
	if !localIP.IsValid() {
		return PortMapping{}, errors.New("no local ipv4 for pcp")
	}
	port := pm.gatewayPort
	if port <= 0 {
		port = natPMPPort
	}
	conn, err := net.DialUDP("udp4", nil, &net.UDPAddr{IP: gw.AsSlice(), Port: port})
	if err != nil {
		return PortMapping{}, err
	}
	defer conn.Close()

	var nonce [12]byte
	_, _ = rand.Read(nonce[:])
	req := buildPCPMapRequest(localIP, nonce, pm.localPort, pm.localPort, defaultPortMapLeaseSeconds)

	deadline := time.Now().Add(350 * time.Millisecond)
	if dl, ok := ctx.Deadline(); ok && dl.Before(deadline) {
		deadline = dl
	}
	_ = conn.SetDeadline(deadline)
	if _, err := conn.Write(req); err != nil {
		return PortMapping{}, err
	}
	buf := make([]byte, 128)
	n, err := conn.Read(buf)
	if err != nil {
		return PortMapping{}, err
	}
	ext, lease, err := parsePCPMapResponse(buf[:n], nonce)
	if err != nil {
		return PortMapping{}, err
	}
	return PortMapping{
		Protocol:     "pcp",
		ExternalAddr: ext,
		InternalPort: pm.localPort,
		LeaseSeconds: lease,
		ObtainedAt:   time.Now(),
		IsGlobalIP:   isGlobalRoutableIPv4(ext.Addr()),
		gatewayIP:    gw,
		pcpNonce:     nonce,
		localIP:      localIP,
	}, nil
}

// ============================================================================
// RFC 6886 NAT-PMP
// ============================================================================

func buildNATPMPMapRequest(internalPort, externalPort uint16, lifetimeSec uint32) []byte {
	req := make([]byte, 12)
	req[0] = 0 // version 0
	req[1] = 1 // opcode 1 = UDP mapping
	binary.BigEndian.PutUint16(req[4:6], internalPort)
	binary.BigEndian.PutUint16(req[6:8], externalPort)
	binary.BigEndian.PutUint32(req[8:12], lifetimeSec)
	return req
}

func parseNATPMPPublicAddrResponse(resp []byte) (netip.Addr, error) {
	if len(resp) < 12 {
		return netip.Addr{}, errors.New("nat-pmp addr response too short")
	}
	if resp[0] != 0 || resp[1] != 128 {
		return netip.Addr{}, errors.New("unexpected nat-pmp addr response header")
	}
	resCode := binary.BigEndian.Uint16(resp[2:4])
	if resCode != 0 {
		return netip.Addr{}, fmt.Errorf("nat-pmp error code %d", resCode)
	}
	ip := netip.AddrFrom4([4]byte{resp[8], resp[9], resp[10], resp[11]})
	if !ip.IsValid() || ip.IsUnspecified() {
		return netip.Addr{}, errors.New("nat-pmp returned unspecified ip")
	}
	return ip, nil
}

func parseNATPMPMapResponse(resp []byte) (uint16, uint32, error) {
	if len(resp) < 16 {
		return 0, 0, errors.New("nat-pmp map response too short")
	}
	if resp[0] != 0 || resp[1] != 129 {
		return 0, 0, errors.New("unexpected nat-pmp map response header")
	}
	resCode := binary.BigEndian.Uint16(resp[2:4])
	if resCode != 0 {
		return 0, 0, fmt.Errorf("nat-pmp map error code %d", resCode)
	}
	extPort := binary.BigEndian.Uint16(resp[10:12])
	lease := binary.BigEndian.Uint32(resp[12:16])
	if extPort == 0 {
		return 0, 0, errors.New("nat-pmp assigned port 0")
	}
	return extPort, lease, nil
}

func (pm *PortMapper) mapNATPMP(ctx context.Context, gw, localIP netip.Addr) (PortMapping, error) {
	port := pm.gatewayPort
	if port <= 0 {
		port = natPMPPort
	}
	conn, err := net.DialUDP("udp4", nil, &net.UDPAddr{IP: gw.AsSlice(), Port: port})
	if err != nil {
		return PortMapping{}, err
	}
	defer conn.Close()

	deadline := time.Now().Add(400 * time.Millisecond)
	if dl, ok := ctx.Deadline(); ok && dl.Before(deadline) {
		deadline = dl
	}
	_ = conn.SetDeadline(deadline)

	// Step 1: Query External Address (op 0)
	if _, err := conn.Write([]byte{0, 0}); err != nil {
		return PortMapping{}, err
	}
	buf := make([]byte, 64)
	n, err := conn.Read(buf)
	if err != nil {
		return PortMapping{}, err
	}
	extIP, err := parseNATPMPPublicAddrResponse(buf[:n])
	if err != nil {
		return PortMapping{}, err
	}

	// Step 2: Request UDP Port Mapping (op 1)
	req := buildNATPMPMapRequest(pm.localPort, pm.localPort, defaultPortMapLeaseSeconds)
	if _, err := conn.Write(req); err != nil {
		return PortMapping{}, err
	}
	n, err = conn.Read(buf)
	if err != nil {
		return PortMapping{}, err
	}
	extPort, lease, err := parseNATPMPMapResponse(buf[:n])
	if err != nil {
		return PortMapping{}, err
	}

	return PortMapping{
		Protocol:     "natpmp",
		ExternalAddr: netip.AddrPortFrom(extIP, extPort),
		InternalPort: pm.localPort,
		LeaseSeconds: lease,
		ObtainedAt:   time.Now(),
		IsGlobalIP:   isGlobalRoutableIPv4(extIP),
		gatewayIP:    gw,
		localIP:      localIP,
	}, nil
}

// ============================================================================
// UPnP IGD (SSDP M-SEARCH + XML Service Discovery + SOAP AddPortMapping)
// ============================================================================

var upnpServiceTypes = []string{
	"urn:schemas-upnp-org:service:WANIPConnection:2",
	"urn:schemas-upnp-org:service:WANIPConnection:1",
	"urn:schemas-upnp-org:service:WANPPPConnection:1",
}

func isSafeLocalUPnPURL(raw string) (*url.URL, bool) {
	u, err := url.Parse(strings.TrimSpace(raw))
	if err != nil || (u.Scheme != "http" && u.Scheme != "https") || u.Host == "" {
		return nil, false
	}
	host := u.Hostname()
	ip, err := netip.ParseAddr(host)
	if err != nil {
		return nil, false
	}
	ip = ip.Unmap()
	if !ip.Is4() {
		return nil, false
	}
	// SSRF guard: only contact local LAN, link-local, or loopback (for tests) router endpoints!
	if ip.IsPrivate() || ip.IsLinkLocalUnicast() || ip.IsLoopback() {
		return u, true
	}
	return nil, false
}

func parseSSDPLocation(raw []byte) string {
	lines := strings.Split(string(raw), "\n")
	for _, line := range lines {
		line = strings.TrimSpace(line)
		if len(line) > 9 && strings.EqualFold(line[:9], "LOCATION:") {
			return strings.TrimSpace(line[9:])
		}
	}
	return ""
}

type upnpRootDesc struct {
	URLBase string         `xml:"URLBase"`
	Device  upnpDeviceDesc `xml:"device"`
}

type upnpDeviceDesc struct {
	ServiceList []upnpServiceDesc `xml:"serviceList>service"`
	DeviceList  []upnpDeviceDesc  `xml:"deviceList>device"`
}

type upnpServiceDesc struct {
	ServiceType string `xml:"serviceType"`
	ControlURL  string `xml:"controlURL"`
}

func findUPnPWANService(root *upnpRootDesc) (serviceType, controlURL string) {
	var all []upnpServiceDesc
	var walk func(d upnpDeviceDesc)
	walk = func(d upnpDeviceDesc) {
		all = append(all, d.ServiceList...)
		for _, sub := range d.DeviceList {
			walk(sub)
		}
	}
	walk(root.Device)

	for _, wanted := range upnpServiceTypes {
		for _, svc := range all {
			if strings.EqualFold(strings.TrimSpace(svc.ServiceType), wanted) && strings.TrimSpace(svc.ControlURL) != "" {
				return strings.TrimSpace(svc.ServiceType), strings.TrimSpace(svc.ControlURL)
			}
		}
	}
	return "", ""
}

func (pm *PortMapper) discoverUPnPLocations(ctx context.Context) []string {
	pm.mu.RLock()
	target := pm.ssdpTargetOverride
	pm.mu.RUnlock()
	if target == "" {
		target = ssdpMulticastAddr
	}
	dst, err := net.ResolveUDPAddr("udp4", target)
	if err != nil {
		return nil
	}
	conn, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4zero, Port: 0})
	if err != nil {
		return nil
	}
	defer conn.Close()

	searchTargets := []string{
		"urn:schemas-upnp-org:device:InternetGatewayDevice:1",
		"urn:schemas-upnp-org:service:WANIPConnection:1",
	}
	for _, st := range searchTargets {
		msg := fmt.Sprintf(
			"M-SEARCH * HTTP/1.1\r\nHOST: 239.255.255.250:1900\r\nMAN: \"ssdp:discover\"\r\nMX: 1\r\nST: %s\r\n\r\n",
			st,
		)
		_, _ = conn.WriteToUDP([]byte(msg), dst)
	}

	deadline := time.Now().Add(650 * time.Millisecond)
	if dl, ok := ctx.Deadline(); ok && dl.Before(deadline) {
		deadline = dl
	}
	_ = conn.SetReadDeadline(deadline)

	seen := make(map[string]bool)
	var locations []string
	buf := make([]byte, 4096)
	for {
		n, _, err := conn.ReadFromUDP(buf)
		if err != nil {
			break
		}
		if loc := parseSSDPLocation(buf[:n]); loc != "" && !seen[loc] {
			seen[loc] = true
			locations = append(locations, loc)
			if len(locations) >= 4 {
				break
			}
		}
	}
	return locations
}

func (pm *PortMapper) mapUPnP(ctx context.Context, localIP netip.Addr) (PortMapping, error) {
	if !localIP.IsValid() {
		return PortMapping{}, errors.New("no local ipv4 for upnp")
	}
	locations := pm.discoverUPnPLocations(ctx)
	if len(locations) == 0 {
		return PortMapping{}, errors.New("no upnp igd discovered")
	}

	var lastErr error
	for _, loc := range locations {
		baseURL, ok := isSafeLocalUPnPURL(loc)
		if !ok {
			continue
		}
		req, err := http.NewRequestWithContext(ctx, http.MethodGet, baseURL.String(), nil)
		if err != nil {
			lastErr = err
			continue
		}
		resp, err := pm.httpClient.Do(req)
		if err != nil {
			lastErr = err
			continue
		}
		body, readErr := io.ReadAll(io.LimitReader(resp.Body, 256*1024))
		_ = resp.Body.Close()
		if readErr != nil || resp.StatusCode < 200 || resp.StatusCode >= 300 {
			lastErr = fmt.Errorf("upnp desc status %d", resp.StatusCode)
			continue
		}

		var root upnpRootDesc
		if err := xml.Unmarshal(body, &root); err != nil {
			lastErr = err
			continue
		}
		svcType, ctrlPath := findUPnPWANService(&root)
		if svcType == "" || ctrlPath == "" {
			lastErr = errors.New("no WANIPConnection/WANPPPConnection service")
			continue
		}

		resolveBase := baseURL
		if strings.TrimSpace(root.URLBase) != "" {
			if ub, ok := isSafeLocalUPnPURL(root.URLBase); ok {
				resolveBase = ub
			}
		}
		ctrlRef, err := url.Parse(ctrlPath)
		if err != nil {
			lastErr = err
			continue
		}
		ctrlURL := resolveBase.ResolveReference(ctrlRef)
		if _, safe := isSafeLocalUPnPURL(ctrlURL.String()); !safe {
			continue
		}

		extIP, err := pm.upnpGetExternalIP(ctx, ctrlURL.String(), svcType)
		if err != nil {
			lastErr = err
			continue
		}

		lease := uint32(defaultPortMapLeaseSeconds)
		if err := pm.upnpAddPortMapping(ctx, ctrlURL.String(), svcType, pm.localPort, pm.localPort, localIP.String(), lease); err != nil {
			// Some routers reject non-zero leases (UPnP error 725 OnlyPermanentLeasesSupported)
			if err2 := pm.upnpAddPortMapping(ctx, ctrlURL.String(), svcType, pm.localPort, pm.localPort, localIP.String(), 0); err2 != nil {
				lastErr = err
				continue
			}
			lease = 0
		}

		return PortMapping{
			Protocol:     "upnp",
			ExternalAddr: netip.AddrPortFrom(extIP, pm.localPort),
			InternalPort: pm.localPort,
			LeaseSeconds: lease,
			ObtainedAt:   time.Now(),
			IsGlobalIP:   isGlobalRoutableIPv4(extIP),
			upnpControl:  ctrlURL.String(),
			upnpService:  svcType,
			localIP:      localIP,
		}, nil
	}
	if lastErr == nil {
		lastErr = errors.New("upnp port mapping failed")
	}
	return PortMapping{}, lastErr
}

func (pm *PortMapper) upnpSOAPCall(ctx context.Context, controlURL, serviceType, action, bodyXML string) ([]byte, error) {
	envelope := fmt.Sprintf(
		`<?xml version="1.0"?><s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" s:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/"><s:Body><u:%s xmlns:u="%s">%s</u:%s></s:Body></s:Envelope>`,
		action, serviceType, bodyXML, action,
	)
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, controlURL, strings.NewReader(envelope))
	if err != nil {
		return nil, err
	}
	req.Header.Set("Content-Type", `text/xml; charset="utf-8"`)
	req.Header.Set("SOAPACTION", fmt.Sprintf(`"%s#%s"`, serviceType, action))

	resp, err := pm.httpClient.Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	raw, err := io.ReadAll(io.LimitReader(resp.Body, 64*1024))
	if err != nil {
		return nil, err
	}
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		return raw, fmt.Errorf("upnp %s HTTP %d", action, resp.StatusCode)
	}
	return raw, nil
}

func parseUPnPExternalIPXML(raw []byte) (netip.Addr, error) {
	dec := xml.NewDecoder(bytes.NewReader(raw))
	for {
		tok, err := dec.Token()
		if err != nil {
			break
		}
		if se, ok := tok.(xml.StartElement); ok && strings.EqualFold(se.Name.Local, "NewExternalIPAddress") {
			var val string
			if err := dec.DecodeElement(&val, &se); err == nil {
				if ip, perr := netip.ParseAddr(strings.TrimSpace(val)); perr == nil && ip.Is4() && !ip.IsUnspecified() {
					return ip, nil
				}
			}
		}
	}
	return netip.Addr{}, errors.New("missing NewExternalIPAddress in upnp response")
}

func (pm *PortMapper) upnpGetExternalIP(ctx context.Context, controlURL, serviceType string) (netip.Addr, error) {
	raw, err := pm.upnpSOAPCall(ctx, controlURL, serviceType, "GetExternalIPAddress", "")
	if err != nil {
		return netip.Addr{}, err
	}
	return parseUPnPExternalIPXML(raw)
}

func (pm *PortMapper) upnpAddPortMapping(ctx context.Context, controlURL, serviceType string, extPort, intPort uint16, localIP string, leaseSec uint32) error {
	body := fmt.Sprintf(
		`<NewRemoteHost></NewRemoteHost><NewExternalPort>%d</NewExternalPort><NewProtocol>UDP</NewProtocol><NewInternalPort>%d</NewInternalPort><NewInternalClient>%s</NewInternalClient><NewEnabled>1</NewEnabled><NewPortMappingDescription>SSHMon Mesh</NewPortMappingDescription><NewLeaseDuration>%d</NewLeaseDuration>`,
		extPort, intPort, localIP, leaseSec,
	)
	_, err := pm.upnpSOAPCall(ctx, controlURL, serviceType, "AddPortMapping", body)
	return err
}

func (pm *PortMapper) upnpDeletePortMapping(ctx context.Context, controlURL, serviceType string, extPort uint16) {
	body := fmt.Sprintf(
		`<NewRemoteHost></NewRemoteHost><NewExternalPort>%d</NewExternalPort><NewProtocol>UDP</NewProtocol>`,
		extPort,
	)
	_, _ = pm.upnpSOAPCall(ctx, controlURL, serviceType, "DeletePortMapping", body)
}

func (pm *PortMapper) deleteMapping(ctx context.Context, m *PortMapping) {
	if m == nil {
		return
	}
	port := pm.gatewayPort
	if port <= 0 {
		port = natPMPPort
	}
	switch m.Protocol {
	case "upnp":
		if m.upnpControl != "" && m.upnpService != "" {
			pm.upnpDeletePortMapping(ctx, m.upnpControl, m.upnpService, m.ExternalAddr.Port())
		}
	case "natpmp":
		if m.gatewayIP.IsValid() {
			if c, err := net.DialUDP("udp4", nil, &net.UDPAddr{IP: m.gatewayIP.AsSlice(), Port: port}); err == nil {
				_ = c.SetDeadline(time.Now().Add(400 * time.Millisecond))
				_, _ = c.Write(buildNATPMPMapRequest(m.InternalPort, 0, 0))
				_ = c.Close()
			}
		}
	case "pcp":
		if m.gatewayIP.IsValid() && m.localIP.IsValid() {
			if c, err := net.DialUDP("udp4", nil, &net.UDPAddr{IP: m.gatewayIP.AsSlice(), Port: port}); err == nil {
				_ = c.SetDeadline(time.Now().Add(400 * time.Millisecond))
				_, _ = c.Write(buildPCPMapRequest(m.localIP, m.pcpNonce, m.InternalPort, 0, 0))
				_ = c.Close()
			}
		}
	}
}
