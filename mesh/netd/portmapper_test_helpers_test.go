package netd

import (
	"context"
	"encoding/binary"
	"errors"
	"fmt"
	"net"
	"net/http/httptest"
	"net/netip"
	"strings"
	"testing"
	"time"
)

const (
	testUPnPRootDescXML = `<?xml version="1.0"?>
<root xmlns="urn:schemas-upnp-org:device-1-0">
  <device>
    <UDN>uuid:test-igd-router-1</UDN>
    <deviceList>
      <device>
        <serviceList>
          <service>
            <serviceType>urn:schemas-upnp-org:service:WANIPConnection:1</serviceType>
            <controlURL>/ctl/IPConn</controlURL>
          </service>
        </serviceList>
      </device>
    </deviceList>
  </device>
</root>`
	testUPnPAddOKXML    = `<?xml version="1.0"?><s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/"><s:Body><u:AddPortMappingResponse xmlns:u="urn:schemas-upnp-org:service:WANIPConnection:1"></u:AddPortMappingResponse></s:Body></s:Envelope>`
	testUPnPDeleteOKXML = `<?xml version="1.0"?><s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/"><s:Body><u:DeletePortMappingResponse xmlns:u="urn:schemas-upnp-org:service:WANIPConnection:1"></u:DeletePortMappingResponse></s:Body></s:Envelope>`
)

func testUPnPRootDescXMLWith(udn, controlURL string) string {
	return fmt.Sprintf(`<?xml version="1.0"?>
<root xmlns="urn:schemas-upnp-org:device-1-0">
  <device>
    <UDN>%s</UDN>
    <deviceList>
      <device>
        <serviceList>
          <service>
            <serviceType>urn:schemas-upnp-org:service:WANIPConnection:1</serviceType>
            <controlURL>%s</controlURL>
          </service>
        </serviceList>
      </device>
    </deviceList>
  </device>
</root>`, udn, controlURL)
}

func testUPnPExternalIPXML(ip string) string {
	return fmt.Sprintf(
		`<?xml version="1.0"?><s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/"><s:Body><u:GetExternalIPAddressResponse xmlns:u="urn:schemas-upnp-org:service:WANIPConnection:1"><NewExternalIPAddress>%s</NewExternalIPAddress></u:GetExternalIPAddressResponse></s:Body></s:Envelope>`,
		ip,
	)
}

func testUPnPGetSpecificOKXML(clientIP string, internalPort uint16) string {
	return fmt.Sprintf(
		`<?xml version="1.0"?><s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/"><s:Body><u:GetSpecificPortMappingEntryResponse xmlns:u="urn:schemas-upnp-org:service:WANIPConnection:1"><NewInternalPort>%d</NewInternalPort><NewInternalClient>%s</NewInternalClient><NewEnabled>1</NewEnabled><NewPortMappingDescription>SSHMon Mesh</NewPortMappingDescription><NewLeaseDuration>1800</NewLeaseDuration></u:GetSpecificPortMappingEntryResponse></s:Body></s:Envelope>`,
		internalPort, clientIP,
	)
}

func testUPnPFaultXML(code int, desc string) string {
	return fmt.Sprintf(`<?xml version="1.0"?>
<s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/">
  <s:Body>
    <s:Fault>
      <faultcode>s:Client</faultcode>
      <faultstring>UPnPError</faultstring>
      <detail>
        <UPnPError xmlns="urn:schemas-upnp-org:control-1-0">
          <errorCode>%d</errorCode>
          <errorDescription>%s</errorDescription>
        </UPnPError>
      </detail>
    </s:Fault>
  </s:Body>
</s:Envelope>`, code, desc)
}

func extractXMLTagUint32(raw []byte, tag string) (uint32, bool) {
	openTag := "<" + tag + ">"
	closeTag := "</" + tag + ">"
	s := string(raw)
	i := strings.Index(s, openTag)
	if i < 0 {
		return 0, false
	}
	s = s[i+len(openTag):]
	j := strings.Index(s, closeTag)
	if j < 0 {
		return 0, false
	}
	var v uint32
	if _, err := fmt.Sscanf(strings.TrimSpace(s[:j]), "%d", &v); err != nil {
		return 0, false
	}
	return v, true
}

func extractXMLTagString(raw []byte, tag string) (string, bool) {
	openTag := "<" + tag + ">"
	closeTag := "</" + tag + ">"
	s := string(raw)
	i := strings.Index(s, openTag)
	if i < 0 {
		return "", false
	}
	s = s[i+len(openTag):]
	j := strings.Index(s, closeTag)
	if j < 0 {
		return "", false
	}
	return strings.TrimSpace(s[:j]), true
}

// storeMapping is a test-only helper retained strictly in _test.go for untouched
// out-of-scope daemon_status_sources_test.go so production code has a single mapping write path.
func (pm *PortMapper) storeMapping(m *PortMapping, errStr string) {
	pm.ownerSem <- struct{}{}
	pm.mu.Lock()
	if !pm.closed && pm.enabled {
		if m != nil {
			cp := *m
			pm.mapping = &cp
			pm.mappingUncertain = false
		} else {
			pm.mapping = nil
			pm.mappingUncertain = false
		}
		pm.lastErr = errStr
	}
	pm.mu.Unlock()
	<-pm.ownerSem
	pm.notifyStatusIfChanged()
}

// attachVirtualUPnPRouterWithDial wires pm to talk to local httptest.Server(s) while keeping
// the real production SSRF validator (RFC1918/link-local only, no loopback, no proxy,
// no redirects, localIP binding, pre-send discoveryCtx dial abort, and keep-alive reuse in
// per-teardown scoped clients) active.
func attachVirtualUPnPRouterWithDial(
	pm *PortMapper,
	routes func(localIP netip.Addr, addr string) (string, error),
	discoveries []ssdpDiscovery,
) {
	dialFn := func(ctx context.Context, _ string, addr string) (net.Conn, error) {
		host, _, err := net.SplitHostPort(addr)
		if err != nil {
			return nil, preSendDialError{err: err}
		}
		ip, err := netip.ParseAddr(host)
		if err != nil || !isSafeLocalUPnPAddr(ip) {
			return nil, preSendDialError{err: fmt.Errorf("%w: %q", errUPnPDialBlocked, host)}
		}
		localIP, ok := upnpLocalIPFromContext(ctx)
		if !ok {
			return nil, preSendDialError{err: errors.New("missing local ipv4 binding for upnp dial")}
		}
		dialCtx := upnpDialContext(ctx)
		if err := dialCtx.Err(); err != nil {
			return nil, preSendDialError{err: err}
		}
		target, err := routes(localIP, addr)
		if err != nil {
			return nil, preSendDialError{err: err}
		}
		var d net.Dialer
		conn, err := d.DialContext(dialCtx, "tcp4", target)
		if err != nil {
			return nil, preSendDialError{err: err}
		}
		return conn, nil
	}
	pm.upnpDialFunc = dialFn
	pm.httpClient = newPortMapperHTTPClient(dialFn)
	pm.ssdpScanFunc = func(context.Context) ([]ssdpDiscovery, error) {
		return append([]ssdpDiscovery(nil), discoveries...), nil
	}
}

func attachVirtualUPnPRouter(pm *PortMapper, routes map[string]string, discoveries []ssdpDiscovery) {
	attachVirtualUPnPRouterWithDial(pm, func(_ netip.Addr, addr string) (string, error) {
		host, _, _ := net.SplitHostPort(addr)
		if target, ok := routes[addr]; ok {
			return target, nil
		}
		if target, ok := routes[host]; ok {
			return target, nil
		}
		return "", fmt.Errorf("no virtual test route for %s", addr)
	}, discoveries)
}

func attachSingleVirtualUPnP(t *testing.T, pm *PortMapper, routerIP string, srv *httptest.Server) string {
	t.Helper()
	virtHost := routerIP + ":49152"
	srcIP := netip.MustParseAddr(routerIP)
	attachVirtualUPnPRouter(pm,
		map[string]string{virtHost: srv.Listener.Addr().String()},
		[]ssdpDiscovery{{Location: "http://" + virtHost + "/rootDesc.xml", SourceIP: srcIP}},
	)
	return "http://" + virtHost
}

func attachVirtualUDPGateway(pm *PortMapper, gwConn *net.UDPConn, onDial func(localIP, gwIP netip.Addr) error) {
	targetAddr := gwConn.LocalAddr().(*net.UDPAddr)
	pm.dialUDPFunc = func(localIP, gatewayIP netip.Addr, _ int) (net.Conn, error) {
		if onDial != nil {
			if err := onDial(localIP, gatewayIP); err != nil {
				return nil, err
			}
		}
		return net.DialUDP("udp4", nil, targetAddr)
	}
}

func writePCPResponse(conn *net.UDPConn, dst *net.UDPAddr, req []byte, resultCode byte, lease uint32, extIP [4]byte, extPort uint16) {
	resp := make([]byte, 60)
	resp[0] = 2
	resp[1] = 0x81
	resp[3] = resultCode
	binary.BigEndian.PutUint32(resp[4:8], lease)
	copy(resp[24:36], req[24:36])
	resp[36] = 17
	copy(resp[40:42], req[40:42])
	if lease > 0 && resultCode == 0 {
		binary.BigEndian.PutUint16(resp[42:44], extPort)
		resp[54] = 0xff
		resp[55] = 0xff
		copy(resp[56:60], extIP[:])
	}
	_, _ = conn.WriteToUDP(resp, dst)
}

func writeNATPMPMapResp(conn *net.UDPConn, dst *net.UDPAddr, resCode uint16, intPort, extPort uint16, lease uint32) {
	var resp [16]byte
	resp[0] = 0
	resp[1] = 129
	binary.BigEndian.PutUint16(resp[2:4], resCode)
	binary.BigEndian.PutUint16(resp[8:10], intPort)
	binary.BigEndian.PutUint16(resp[10:12], extPort)
	binary.BigEndian.PutUint32(resp[12:16], lease)
	_, _ = conn.WriteToUDP(resp[:], dst)
}

func writeNATPMPAddrResp(conn *net.UDPConn, dst *net.UDPAddr, extIP [4]byte) {
	var resp [12]byte
	resp[0] = 0
	resp[1] = 128
	copy(resp[8:12], extIP[:])
	_, _ = conn.WriteToUDP(resp[:], dst)
}

func disableUPnPForTest(pm *PortMapper) {
	pm.ssdpScanFunc = func(context.Context) ([]ssdpDiscovery, error) { return nil, nil }
}

func disableUDPForTest(pm *PortMapper) {
	pm.dialUDPFunc = func(netip.Addr, netip.Addr, int) (net.Conn, error) {
		return nil, &net.OpError{Op: "dial", Net: "udp4", Err: errTestUDPDisabled}
	}
}

var errTestUDPDisabled = fmt.Errorf("udp gateway disabled in test")

func waitBarrierOrFail(t *testing.T, label string, entered <-chan struct{}, probeDone <-chan error) {
	t.Helper()
	select {
	case <-entered:
	case err := <-probeDone:
		t.Fatalf("ProbeAndMap exited before reaching %s barrier: %v", label, err)
	case <-time.After(2 * time.Second):
		t.Fatalf("timed out waiting for %s barrier", label)
	}
}

func waitActiveProbeSealed(t *testing.T, pm *PortMapper) {
	t.Helper()
	pm.mu.RLock()
	pc := pm.activeProbe
	pm.mu.RUnlock()
	if pc == nil {
		t.Fatal("expected activeProbe to be non-nil while blocked at barrier")
	}
	select {
	case <-pc.sealedCh:
	case <-time.After(2 * time.Second):
		t.Fatal("timed out waiting for activeProbe.sealedCh")
	}
}

func assertNotDone(t *testing.T, label string, done <-chan struct{}) {
	t.Helper()
	select {
	case <-done:
		t.Fatalf("%s returned prematurely before barrier released", label)
	default:
	}
}

func waitDoneOrFail(t *testing.T, label string, done <-chan struct{}) {
	t.Helper()
	select {
	case <-done:
	case <-time.After(2 * time.Second):
		t.Fatalf("timed out waiting for %s", label)
	}
}

func waitProbeErr(t *testing.T, probeDone <-chan error, want error) {
	t.Helper()
	select {
	case err := <-probeDone:
		if !errors.Is(err, want) {
			t.Fatalf("expected %v from interrupted ProbeAndMap, got %v", want, err)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("timed out waiting for ProbeAndMap goroutine to exit")
	}
}
