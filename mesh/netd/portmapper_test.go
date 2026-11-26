package netd

import (
	"context"
	"encoding/binary"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

func TestPortMapperNATPMPRoundTripAndCloseDelete(t *testing.T) {
	gwConn, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 0})
	if err != nil {
		t.Fatalf("listen mock natpmp gateway: %v", err)
	}
	defer gwConn.Close()

	var deleted atomic.Bool
	go func() {
		buf := make([]byte, 128)
		for {
			n, src, rerr := gwConn.ReadFromUDP(buf)
			if rerr != nil {
				return
			}
			// Reject PCP (ver=2) so PortMapper falls back to NAT-PMP (ver=0)
			if n >= 2 && buf[0] == 2 {
				continue
			}
			if n == 2 && buf[0] == 0 && buf[1] == 0 {
				var resp [12]byte
				resp[0] = 0
				resp[1] = 128
				copy(resp[8:12], []byte{198, 51, 100, 42})
				_, _ = gwConn.WriteToUDP(resp[:], src)
				continue
			}
			if n >= 12 && buf[0] == 0 && buf[1] == 1 {
				intPort := binary.BigEndian.Uint16(buf[4:6])
				extPort := binary.BigEndian.Uint16(buf[6:8])
				lease := binary.BigEndian.Uint32(buf[8:12])
				if lease == 0 {
					deleted.Store(true)
					continue
				}
				var resp [16]byte
				resp[0] = 0
				resp[1] = 129
				binary.BigEndian.PutUint16(resp[8:10], intPort)
				binary.BigEndian.PutUint16(resp[10:12], extPort)
				binary.BigEndian.PutUint32(resp[12:16], lease)
				_, _ = gwConn.WriteToUDP(resp[:], src)
			}
		}
	}()

	pm := NewPortMapper(51820, true)
	pm.gatewayOverride = netip.MustParseAddr("127.0.0.1")
	pm.gatewayPort = gwConn.LocalAddr().(*net.UDPAddr).Port
	pm.localIPOverride = netip.MustParseAddr("192.168.1.50")

	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	m, err := pm.ProbeAndMap(ctx)
	if err != nil {
		t.Fatalf("ProbeAndMap NAT-PMP failed: %v", err)
	}
	if m.Protocol != "natpmp" {
		t.Fatalf("expected natpmp protocol, got %q", m.Protocol)
	}
	if m.ExternalAddr.String() != "198.51.100.42:51820" || !m.IsGlobalIP {
		t.Fatalf("unexpected external mapping: %+v", m)
	}
	if !strings.HasPrefix(pm.StatusString(), "natpmp: 198.51.100.42:51820") {
		t.Fatalf("unexpected status string: %s", pm.StatusString())
	}

	pm.Close()
	deadline := time.Now().Add(time.Second)
	for time.Now().Before(deadline) && !deleted.Load() {
		time.Sleep(10 * time.Millisecond)
	}
	if !deleted.Load() {
		t.Fatalf("expected NAT-PMP delete mapping on Close()")
	}
}

func TestPortMapperPCPRoundTripAndCloseDelete(t *testing.T) {
	gwConn, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 0})
	if err != nil {
		t.Fatalf("listen mock pcp gateway: %v", err)
	}
	defer gwConn.Close()

	var deleted atomic.Bool
	go func() {
		buf := make([]byte, 128)
		for {
			n, src, rerr := gwConn.ReadFromUDP(buf)
			if rerr != nil {
				return
			}
			if n < 60 || buf[0] != 2 || buf[1] != 1 {
				continue
			}
			lease := binary.BigEndian.Uint32(buf[4:8])
			if lease == 0 {
				deleted.Store(true)
				continue
			}
			resp := make([]byte, 60)
			resp[0] = 2
			resp[1] = 0x81
			resp[3] = 0 // success
			binary.BigEndian.PutUint32(resp[4:8], lease)
			copy(resp[24:36], buf[24:36]) // echo nonce
			resp[36] = 17
			copy(resp[40:42], buf[40:42])
			binary.BigEndian.PutUint16(resp[42:44], 54321)
			// IPv4-mapped IPv6 for 203.0.113.77
			resp[54] = 0xff
			resp[55] = 0xff
			copy(resp[56:60], []byte{203, 0, 113, 77})
			_, _ = gwConn.WriteToUDP(resp, src)
		}
	}()

	pm := NewPortMapper(51821, true)
	pm.gatewayOverride = netip.MustParseAddr("127.0.0.1")
	pm.gatewayPort = gwConn.LocalAddr().(*net.UDPAddr).Port
	pm.localIPOverride = netip.MustParseAddr("192.168.1.51")

	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	m, err := pm.ProbeAndMap(ctx)
	if err != nil {
		t.Fatalf("ProbeAndMap PCP failed: %v", err)
	}
	if m.Protocol != "pcp" || m.ExternalAddr.String() != "203.0.113.77:54321" || !m.IsGlobalIP {
		t.Fatalf("unexpected PCP mapping: %+v", m)
	}

	pm.Close()
	deadline := time.Now().Add(time.Second)
	for time.Now().Before(deadline) && !deleted.Load() {
		time.Sleep(10 * time.Millisecond)
	}
	if !deleted.Load() {
		t.Fatalf("expected PCP delete mapping on Close()")
	}
}

func TestPortMapperUPnPIGDRoundTripAndSSRFGuard(t *testing.T) {
	if _, ok := isSafeLocalUPnPURL("http://8.8.8.8:1900/rootDesc.xml"); ok {
		t.Fatalf("public IP UPnP location URL must be rejected by SSRF guard")
	}
	if _, ok := isSafeLocalUPnPURL("http://192.168.1.1:49152/rootDesc.xml"); !ok {
		t.Fatalf("RFC1918 router UPnP location URL must be allowed")
	}

	var added, deleted atomic.Bool
	httpSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/rootDesc.xml":
			w.Header().Set("Content-Type", "text/xml")
			_, _ = io.WriteString(w, `<?xml version="1.0"?>
<root xmlns="urn:schemas-upnp-org:device-1-0">
  <device>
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
</root>`)
		case "/ctl/IPConn":
			action := r.Header.Get("SOAPACTION")
			switch {
			case strings.Contains(action, "GetExternalIPAddress"):
				_, _ = io.WriteString(w, `<s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/"><s:Body><u:GetExternalIPAddressResponse xmlns:u="urn:schemas-upnp-org:service:WANIPConnection:1"><NewExternalIPAddress>198.51.100.99</NewExternalIPAddress></u:GetExternalIPAddressResponse></s:Body></s:Envelope>`)
			case strings.Contains(action, "AddPortMapping"):
				added.Store(true)
				w.WriteHeader(http.StatusOK)
			case strings.Contains(action, "DeletePortMapping"):
				deleted.Store(true)
				w.WriteHeader(http.StatusOK)
			default:
				w.WriteHeader(http.StatusBadRequest)
			}
		default:
			w.WriteHeader(http.StatusNotFound)
		}
	}))
	defer httpSrv.Close()

	ssdpConn, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 0})
	if err != nil {
		t.Fatalf("listen mock ssdp: %v", err)
	}
	defer ssdpConn.Close()

	go func() {
		buf := make([]byte, 2048)
		for {
			n, src, rerr := ssdpConn.ReadFromUDP(buf)
			if rerr != nil {
				return
			}
			if strings.Contains(string(buf[:n]), "M-SEARCH") {
				resp := fmt.Sprintf("HTTP/1.1 200 OK\r\nLOCATION: %s/rootDesc.xml\r\nST: urn:schemas-upnp-org:service:WANIPConnection:1\r\n\r\n", httpSrv.URL)
				_, _ = ssdpConn.WriteToUDP([]byte(resp), src)
			}
		}
	}()

	pm := NewPortMapper(51822, true)
	pm.gatewayOverride = netip.MustParseAddr("127.0.0.1")
	pm.gatewayPort = 1 // unreachable port so PCP/NAT-PMP fail fast and UPnP runs
	pm.ssdpTargetOverride = ssdpConn.LocalAddr().String()
	pm.localIPOverride = netip.MustParseAddr("192.168.1.52")

	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	m, err := pm.ProbeAndMap(ctx)
	if err != nil {
		t.Fatalf("ProbeAndMap UPnP failed: %v", err)
	}
	if m.Protocol != "upnp" || m.ExternalAddr.String() != "198.51.100.99:51822" || !added.Load() {
		t.Fatalf("unexpected UPnP mapping: %+v (added=%v)", m, added.Load())
	}

	pm.Close()
	if !deleted.Load() {
		t.Fatalf("expected UPnP DeletePortMapping on Close()")
	}
}
