package netd

import (
	"context"
	"encoding/xml"
	"errors"
	"fmt"
	"net"
	"net/http"
	"net/netip"
	"net/url"
	"strings"
	"time"
)

const (
	ssdpDiscoverTimeout        = 650 * time.Millisecond
	ssdpPostFirstWindow        = 100 * time.Millisecond
	maxUPnPDiscoveryCandidates = 4
)

var upnpServiceTypes = []string{
	"urn:schemas-upnp-org:service:WANIPConnection:2",
	"urn:schemas-upnp-org:service:WANIPConnection:1",
	"urn:schemas-upnp-org:service:WANPPPConnection:1",
}

type ssdpDiscovery struct {
	Location string
	SourceIP netip.Addr
}

func parseSSDPLocation(raw []byte) string {
	for _, line := range strings.Split(string(raw), "\n") {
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
	UDN         string            `xml:"UDN"`
	ServiceList []upnpServiceDesc `xml:"serviceList>service"`
	DeviceList  []upnpDeviceDesc  `xml:"deviceList>device"`
}

type upnpServiceDesc struct {
	ServiceType string `xml:"serviceType"`
	ControlURL  string `xml:"controlURL"`
}

func findUPnPWANService(root *upnpRootDesc) (serviceType, controlURL, deviceUDN string) {
	type svcWithUDN struct {
		svc upnpServiceDesc
		udn string
	}
	rootUDN := strings.ToLower(strings.TrimSpace(root.Device.UDN))
	var all []svcWithUDN
	var walk func(d upnpDeviceDesc, inheritedUDN string)
	walk = func(d upnpDeviceDesc, inheritedUDN string) {
		udn := inheritedUDN
		if udn == "" {
			udn = strings.ToLower(strings.TrimSpace(d.UDN))
		}
		for _, svc := range d.ServiceList {
			all = append(all, svcWithUDN{svc: svc, udn: udn})
		}
		for _, sub := range d.DeviceList {
			walk(sub, udn)
		}
	}
	walk(root.Device, rootUDN)

	for _, wanted := range upnpServiceTypes {
		for _, entry := range all {
			if strings.EqualFold(strings.TrimSpace(entry.svc.ServiceType), wanted) && strings.TrimSpace(entry.svc.ControlURL) != "" {
				return wanted, strings.TrimSpace(entry.svc.ControlURL), entry.udn
			}
		}
	}
	return "", "", ""
}

func (pm *PortMapper) discoverUPnPLocations(ctx context.Context) ([]ssdpDiscovery, error) {
	pm.mu.RLock()
	scanFn := pm.ssdpScanFunc
	pm.mu.RUnlock()
	if scanFn != nil {
		list, err := scanFn(ctx)
		if len(list) > maxUPnPDiscoveryCandidates {
			list = list[:maxUPnPDiscoveryCandidates]
		}
		return list, err
	}
	dst, err := net.ResolveUDPAddr("udp4", ssdpMulticastAddr)
	if err != nil {
		return nil, err
	}
	conn, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4zero, Port: 0})
	if err != nil {
		return nil, err
	}
	defer conn.Close()
	return discoverUPnPLocationsOnConn(ctx, conn, dst), nil
}

func discoverUPnPLocationsOnConn(ctx context.Context, conn *net.UDPConn, dst *net.UDPAddr) []ssdpDiscovery {
	stop := context.AfterFunc(ctx, func() { _ = conn.SetDeadline(time.Now()) })
	defer stop()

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

	overallDeadline := boundedDeadline(ctx, ssdpDiscoverTimeout)
	_ = conn.SetReadDeadline(overallDeadline)

	seen := make(map[string]bool)
	var locations []ssdpDiscovery
	buf := make([]byte, 4096)
	for {
		n, src, err := conn.ReadFromUDP(buf)
		if err != nil {
			break
		}
		var srcIP netip.Addr
		if src != nil {
			if parsed, ok := netip.AddrFromSlice(src.IP); ok {
				srcIP = parsed.Unmap()
			}
		}
		if loc := parseSSDPLocation(buf[:n]); loc != "" {
			canonKey := canonicalUPnPURLString(loc) + "|" + srcIP.String()
			if !seen[canonKey] {
				seen[canonKey] = true
				locations = append(locations, ssdpDiscovery{Location: loc, SourceIP: srcIP})
				if len(locations) == 1 {
					shortDeadline := time.Now().Add(ssdpPostFirstWindow)
					if shortDeadline.Before(overallDeadline) {
						_ = conn.SetReadDeadline(shortDeadline)
					}
				}
				if len(locations) >= maxUPnPDiscoveryCandidates {
					break
				}
			}
		}
	}
	return locations
}

type resolvedUPnPEndpoint struct {
	descURL    string
	controlURL string
	service    string
	deviceUDN  string
}

func fetchAndResolveUPnPEndpointWithClient(ctx context.Context, client *http.Client, rawLocation string, sourceIP, localIP netip.Addr) (resolvedUPnPEndpoint, error) {
	baseURL, err := validateUPnPURL(rawLocation, sourceIP)
	if err != nil {
		return resolvedUPnPEndpoint{}, err
	}
	canonDesc := canonicalUPnPURL(baseURL)
	req, err := http.NewRequestWithContext(withUPnPLocalIP(ctx, localIP), http.MethodGet, canonDesc, nil)
	if err != nil {
		return resolvedUPnPEndpoint{}, err
	}
	resp, err := client.Do(req)
	if err != nil {
		return resolvedUPnPEndpoint{}, err
	}
	body, readErr := readBoundedBody(resp.Body, maxUPnPDescBytes)
	_ = resp.Body.Close()
	if readErr != nil {
		return resolvedUPnPEndpoint{}, readErr
	}
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		return resolvedUPnPEndpoint{}, fmt.Errorf("upnp desc status %d", resp.StatusCode)
	}

	var root upnpRootDesc
	if err := xml.Unmarshal(body, &root); err != nil {
		return resolvedUPnPEndpoint{}, err
	}
	svcType, ctrlPath, deviceUDN := findUPnPWANService(&root)
	if svcType == "" || ctrlPath == "" {
		return resolvedUPnPEndpoint{}, errors.New("no WANIPConnection/WANPPPConnection service")
	}
	if deviceUDN == "" {
		return resolvedUPnPEndpoint{}, errors.New("upnp device description missing UDN")
	}

	resolveBase := baseURL
	if strings.TrimSpace(root.URLBase) != "" {
		ub, uerr := validateUPnPURL(root.URLBase, sourceIP)
		if uerr != nil {
			return resolvedUPnPEndpoint{}, uerr
		}
		resolveBase = ub
	}
	ctrlRef, err := url.Parse(ctrlPath)
	if err != nil {
		return resolvedUPnPEndpoint{}, err
	}
	ctrlURL := resolveBase.ResolveReference(ctrlRef)
	validatedCtrl, err := validateUPnPURL(ctrlURL.String(), sourceIP)
	if err != nil {
		return resolvedUPnPEndpoint{}, err
	}
	return resolvedUPnPEndpoint{
		descURL:    canonDesc,
		controlURL: canonicalUPnPURL(validatedCtrl),
		service:    svcType,
		deviceUDN:  deviceUDN,
	}, nil
}

func (pm *PortMapper) mapUPnP(pc *probeControl, localIP netip.Addr) (PortMapping, []cleanupCandidate, []PortMapProtocolRejection, error, error) {
	if !localIP.IsValid() || !localIP.Is4() {
		return PortMapping{}, nil, nil, nil, errors.New("no local ipv4 for upnp")
	}
	if err := pc.discoveryCtx.Err(); err != nil {
		return PortMapping{}, nil, nil, nil, err
	}
	discoveries, err := pm.discoverUPnPLocations(pc.discoveryCtx)
	if err != nil {
		return PortMapping{}, nil, nil, nil, err
	}
	if err := pc.discoveryCtx.Err(); err != nil {
		return PortMapping{}, nil, nil, nil, err
	}
	if len(discoveries) == 0 {
		return PortMapping{}, nil, nil, nil, errors.New("no upnp igd discovered")
	}
	if len(discoveries) > maxUPnPDiscoveryCandidates {
		discoveries = discoveries[:maxUPnPDiscoveryCandidates]
	}

	var (
		uncertain  []cleanupCandidate
		rejections []PortMapProtocolRejection
		firstPerm  error
		lastErr    error
	)
	recordRej := func(target string, rerr error) {
		lastErr = rerr
		isPerm := errors.Is(rerr, ErrPermanentLeaseRejected)
		if isPerm && firstPerm == nil {
			firstPerm = rerr
		}
		rejections = append(rejections, PortMapProtocolRejection{
			Protocol:          "upnp",
			Target:            target,
			PermanentLeaseErr: isPerm,
			Err:               rerr.Error(),
			At:                time.Now(),
		})
	}

	for _, disc := range discoveries {
		if err := pc.discoveryCtx.Err(); err != nil {
			return PortMapping{}, uncertain, rejections, firstPerm, err
		}
		ep, err := fetchAndResolveUPnPEndpointWithClient(pc.discoveryCtx, pm.httpClient, disc.Location, disc.SourceIP, localIP)
		if err != nil {
			recordRej(disc.Location, err)
			continue
		}

		extIP, err := upnpGetExternalIPWithClient(withUPnPLocalIP(pc.discoveryCtx, localIP), pm.httpClient, ep.controlURL, ep.service)
		if err != nil {
			recordRej(ep.controlURL, err)
			continue
		}
		if err := pc.discoveryCtx.Err(); err != nil {
			return PortMapping{}, uncertain, rejections, firstPerm, err
		}

		// Always request a finite lease. Never fall back to lease=0 (permanent mapping).
		lease := uint32(defaultPortMapLeaseSeconds)
		candidate := PortMapping{
			Protocol:      "upnp",
			ExternalAddr:  netip.AddrPortFrom(extIP, pm.localPort),
			InternalPort:  pm.localPort,
			LeaseSeconds:  lease,
			upnpControl:   ep.controlURL,
			upnpDescURL:   ep.descURL,
			upnpDeviceUDN: ep.deviceUDN,
			upnpService:   ep.service,
			upnpSourceIP:  disc.SourceIP.Unmap(),
			localIP:       localIP.Unmap(),
		}
		// Pre-send TCP dial uses pc.discoveryCtx (aborts immediately on seal/cancel);
		// post-connect response read uses pc.createCtx for bounded convergence.
		addCtx := withUPnPDialContext(withUPnPLocalIP(pc.createCtx, localIP), pc.discoveryCtx)
		outcome, inFlightUnconverged, err := upnpAddPortMappingWithClient(addCtx, pm.httpClient, ep.controlURL, ep.service, pm.localPort, pm.localPort, localIP.String(), lease)
		if outcome == mapOutcomeConfirmed {
			candidate.ObtainedAt = time.Now()
			candidate.IsGlobalIP = isGlobalRoutableIPv4(extIP)
			return candidate, uncertain, rejections, firstPerm, nil
		}
		recordRej(ep.controlURL, err)
		if outcome == mapOutcomeUncertain {
			uncertain = append(uncertain, cleanupCandidate{
				mapping:         candidate,
				confirmedCreate: false,
				unconverged:     inFlightUnconverged,
			})
		}
		if pc.discoveryCtx.Err() != nil {
			return PortMapping{}, uncertain, rejections, firstPerm, err
		}
	}
	if lastErr == nil {
		lastErr = errors.New("upnp port mapping failed")
	}
	return PortMapping{}, uncertain, rejections, firstPerm, lastErr
}

func upnpGetExternalIPWithClient(ctx context.Context, client *http.Client, controlURL, serviceType string) (netip.Addr, error) {
	status, raw, err := upnpSOAPCallWithClient(ctx, client, controlURL, serviceType, "GetExternalIPAddress", "")
	if err != nil {
		return netip.Addr{}, err
	}
	parsed, perr := parseUPnPSOAPEnvelope(raw, serviceType, "GetExternalIPAddress")
	if perr != nil {
		if status < 200 || status >= 300 {
			return netip.Addr{}, fmt.Errorf("upnp GetExternalIPAddress HTTP %d: %w", status, perr)
		}
		return netip.Addr{}, perr
	}
	if parsed.hasFault {
		return netip.Addr{}, formatUPnPFaultError("GetExternalIPAddress", status, parsed)
	}
	if status < 200 || status >= 300 {
		return netip.Addr{}, fmt.Errorf("upnp GetExternalIPAddress HTTP %d", status)
	}
	ip, err := netip.ParseAddr(parsed.externalIP)
	if err != nil || !ip.Is4() || ip.IsUnspecified() {
		return netip.Addr{}, errors.New("missing or invalid NewExternalIPAddress in upnp response")
	}
	return ip, nil
}

func upnpAddPortMappingWithClient(ctx context.Context, client *http.Client, controlURL, serviceType string, extPort, intPort uint16, localIP string, leaseSec uint32) (mapAttemptOutcome, bool, error) {
	if leaseSec == 0 {
		return mapOutcomeRejected, false, ErrPermanentLeaseRejected
	}
	body := fmt.Sprintf(
		`<NewRemoteHost></NewRemoteHost><NewExternalPort>%d</NewExternalPort><NewProtocol>UDP</NewProtocol><NewInternalPort>%d</NewInternalPort><NewInternalClient>%s</NewInternalClient><NewEnabled>1</NewEnabled><NewPortMappingDescription>SSHMon Mesh</NewPortMappingDescription><NewLeaseDuration>%d</NewLeaseDuration>`,
		extPort, intPort, localIP, leaseSec,
	)
	status, raw, err := upnpSOAPCallWithClient(ctx, client, controlURL, serviceType, "AddPortMapping", body)
	if err != nil {
		var preErr preSendDialError
		if errors.As(err, &preErr) || isDefiniteUDPUnreachable(err) {
			return mapOutcomeRejected, false, err
		}
		// Redirects finished on wire (inFlightUnconverged=false); timeouts/EOF may still be in flight.
		inFlight := !errors.Is(err, errUPnPRedirectForbidden)
		return mapOutcomeUncertain, inFlight, err
	}
	if status >= 300 && status < 400 {
		// #34 §1: Classify ALL HTTP 3xx as unconfirmed BEFORE SOAP Fault parsing.
		return mapOutcomeUncertain, false, fmt.Errorf("upnp AddPortMapping HTTP %d redirect", status)
	}
	parsed, perr := parseUPnPSOAPEnvelope(raw, serviceType, "AddPortMapping")
	if perr == nil && parsed.hasFault {
		return mapOutcomeRejected, false, formatUPnPFaultError("AddPortMapping", status, parsed)
	}
	if status < 200 || status >= 300 {
		return mapOutcomeUncertain, false, fmt.Errorf("upnp AddPortMapping HTTP %d without valid SOAP fault: %v", status, perr)
	}
	if perr != nil || !parsed.hasAction {
		return mapOutcomeUncertain, false, fmt.Errorf("upnp AddPortMapping invalid SOAP response: %v", perr)
	}
	return mapOutcomeConfirmed, false, nil
}

// upnpCleanupCandidate tears down a UPnP mapping on a per-call scoped keep-alive HTTP client
// bound to m.localIP:
//  1. Re-verifies router UDN + canonical controlURL + serviceType via GET rootDesc.xml.
//  2. Confirmed creates proceed directly to DeletePortMapping on the reused connection.
//  3. Unconfirmed creates NEVER blindly send DeletePortMapping; they query
//     GetSpecificPortMappingEntry first (714 -> absent, other client -> skip without delete,
//     own localIP+localPort -> delete, unsupported/error -> refuse delete & report Uncertain).
func (pm *PortMapper) upnpCleanupCandidate(ctx context.Context, cand *cleanupCandidate) (error, bool) {
	m := &cand.mapping
	if m.upnpControl == "" || m.upnpDescURL == "" || m.upnpService == "" || m.upnpDeviceUDN == "" {
		return errors.New("missing upnp teardown metadata"), true
	}
	if !m.localIP.IsValid() || !m.localIP.Is4() {
		return errors.New("missing local ipv4 for upnp teardown"), true
	}
	if _, err := validateUPnPURL(m.upnpControl, m.upnpSourceIP); err != nil {
		return err, true
	}

	pm.mu.RLock()
	dialFn := pm.upnpDialFunc
	pm.mu.RUnlock()
	scopedClient := newScopedUPnPHTTPClient(dialFn)
	defer scopedClient.CloseIdleConnections()

	ep, err := fetchAndResolveUPnPEndpointWithClient(ctx, scopedClient, m.upnpDescURL, m.upnpSourceIP, m.localIP)
	if err != nil {
		return fmt.Errorf("upnp pre-delete identity check failed: %w", err), true
	}
	if ep.deviceUDN != strings.ToLower(strings.TrimSpace(m.upnpDeviceUDN)) ||
		ep.controlURL != canonicalUPnPURLString(m.upnpControl) ||
		ep.service != m.upnpService {
		return fmt.Errorf("upnp router/endpoint identity mismatch before delete: got (%q,%q,%q) want (%q,%q,%q)",
			ep.deviceUDN, ep.controlURL, ep.service, m.upnpDeviceUDN, canonicalUPnPURLString(m.upnpControl), m.upnpService), true
	}

	soapCtx := withUPnPLocalIP(ctx, m.localIP)
	if !cand.confirmedCreate {
		entryBody := fmt.Sprintf(
			`<NewRemoteHost></NewRemoteHost><NewExternalPort>%d</NewExternalPort><NewProtocol>UDP</NewProtocol>`,
			m.ExternalAddr.Port(),
		)
		status, raw, err := upnpSOAPCallWithClient(soapCtx, scopedClient, m.upnpControl, m.upnpService, "GetSpecificPortMappingEntry", entryBody)
		if err != nil {
			return fmt.Errorf("upnp ownership verification failed (skipping blind delete): %w", err), true
		}
		parsed, perr := parseUPnPSOAPEnvelope(raw, m.upnpService, "GetSpecificPortMappingEntry")
		if perr == nil && parsed.hasFault {
			if parsed.faultCode == 714 {
				// #34 §1: 714 NoSuchEntry cleanly settles unconfirmed create (no delete, Uncertain=false).
				return nil, false
			}
			return fmt.Errorf("upnp ownership verification rejected (skipping blind delete): %w", formatUPnPFaultError("GetSpecificPortMappingEntry", status, parsed)), true
		}
		if status < 200 || status >= 300 || perr != nil || !parsed.hasAction {
			return fmt.Errorf("upnp ownership verification returned invalid response HTTP %d (skipping blind delete): %v", status, perr), true
		}
		ownerIP, ipErr := netip.ParseAddr(parsed.internalClient)
		if ipErr != nil || !ownerIP.Is4() {
			return fmt.Errorf("upnp ownership verification returned invalid client %q (skipping blind delete)", parsed.internalClient), true
		}
		if ownerIP.Unmap() != m.localIP.Unmap() || parsed.internalPort != m.InternalPort {
			// #34 §1: Mapping belongs to another LAN host — do NOT delete; cleanly settled (Uncertain=false).
			return nil, false
		}
	}

	delBody := fmt.Sprintf(
		`<NewRemoteHost></NewRemoteHost><NewExternalPort>%d</NewExternalPort><NewProtocol>UDP</NewProtocol>`,
		m.ExternalAddr.Port(),
	)
	status, raw, err := upnpSOAPCallWithClient(soapCtx, scopedClient, m.upnpControl, m.upnpService, "DeletePortMapping", delBody)
	if err != nil {
		return err, true
	}
	parsed, perr := parseUPnPSOAPEnvelope(raw, m.upnpService, "DeletePortMapping")
	if perr == nil && parsed.hasFault {
		return formatUPnPFaultError("DeletePortMapping", status, parsed), true
	}
	if status < 200 || status >= 300 {
		return fmt.Errorf("upnp DeletePortMapping HTTP %d", status), true
	}
	if perr != nil || !parsed.hasAction {
		return fmt.Errorf("upnp DeletePortMapping invalid SOAP response: %v", perr), true
	}
	return nil, cand.unconverged
}
