package server

import (
	"encoding/binary"
	"errors"
	"fmt"
	"net"
	"sync"
)

const (
	stunBindingRequest         uint16 = 0x0001
	stunBindingSuccessResponse uint16 = 0x0101
	stunMagicCookie            uint32 = 0x2112A442
	stunAttrXORMappedAddress   uint16 = 0x0020
	stunHeaderSize                    = 20
)

// STUNServer runs RFC 5389 Binding Request responders on two UDP ports.
type STUNServer struct {
	conns []net.PacketConn
	ports []int
	wg    sync.WaitGroup
}

// StartDualSTUN binds two UDP sockets (port 0 binds ephemeral ports) and starts serving RFC 5389.
func StartDualSTUN(bindHost string, port1, port2 int) (*STUNServer, error) {
	var conns []net.PacketConn
	ports := make([]int, 0, 2)
	for _, p := range []int{port1, port2} {
		if p < 0 {
			conns = append(conns, nil)
			ports = append(ports, 0)
			continue
		}
		addr := fmt.Sprintf("%s:%d", bindHost, p)
		conn, err := net.ListenPacket("udp", addr)
		if err != nil {
			for _, c := range conns {
				if c != nil {
					_ = c.Close()
				}
			}
			return nil, fmt.Errorf("listen stun udp %s: %w", addr, err)
		}
		actualPort := p
		if ua, ok := conn.LocalAddr().(*net.UDPAddr); ok {
			actualPort = ua.Port
		}
		conns = append(conns, conn)
		ports = append(ports, actualPort)
	}
	return StartDualSTUNFromConns(conns, ports), nil
}

// StartDualSTUNFromConns starts RFC 5389 responders over pre-bound PacketConns.
func StartDualSTUNFromConns(conns []net.PacketConn, ports []int) *STUNServer {
	s := &STUNServer{
		ports: append([]int(nil), ports...),
	}
	for _, conn := range conns {
		if conn == nil {
			continue
		}
		s.conns = append(s.conns, conn)
		s.wg.Add(1)
		go s.serveConn(conn)
	}
	return s
}

func (s *STUNServer) Port1() int {
	if len(s.ports) > 0 {
		return s.ports[0]
	}
	return 0
}

func (s *STUNServer) Port2() int {
	if len(s.ports) > 1 {
		return s.ports[1]
	}
	return 0
}

func (s *STUNServer) Close() error {
	var firstErr error
	for _, c := range s.conns {
		if err := c.Close(); err != nil && firstErr == nil {
			firstErr = err
		}
	}
	s.wg.Wait()
	return firstErr
}

func (s *STUNServer) serveConn(conn net.PacketConn) {
	defer s.wg.Done()
	buf := make([]byte, 1500)
	for {
		n, raddr, err := conn.ReadFrom(buf)
		if err != nil {
			if errors.Is(err, net.ErrClosed) {
				return
			}
			return
		}
		udpAddr, ok := raddr.(*net.UDPAddr)
		if !ok {
			continue
		}
		resp, ok := BuildSTUNBindingResponse(buf[:n], udpAddr)
		if !ok {
			continue
		}
		_, _ = conn.WriteTo(resp, raddr)
	}
}

// BuildSTUNBindingResponse validates an RFC 5389 Binding Request and builds a Binding Success Response
// containing XOR-MAPPED-ADDRESS (0x0020) for IPv4 or IPv6.
func BuildSTUNBindingResponse(req []byte, remote *net.UDPAddr) ([]byte, bool) {
	if len(req) < stunHeaderSize || remote == nil {
		return nil, false
	}
	// RFC 5389 Section 6: most significant 2 bits must be 00.
	if req[0]&0xC0 != 0 {
		return nil, false
	}
	msgType := binary.BigEndian.Uint16(req[0:2])
	if msgType != stunBindingRequest {
		return nil, false
	}
	msgLen := int(binary.BigEndian.Uint16(req[2:4]))
	if stunHeaderSize+msgLen > len(req) {
		return nil, false
	}
	cookie := binary.BigEndian.Uint32(req[4:8])
	if cookie != stunMagicCookie {
		return nil, false
	}
	txID := req[8:20]

	var cookieBytes [4]byte
	binary.BigEndian.PutUint32(cookieBytes[:], stunMagicCookie)
	xPort := uint16(remote.Port) ^ uint16(stunMagicCookie>>16)

	if ip4 := remote.IP.To4(); ip4 != nil {
		// 20-byte header + 4-byte attr header + 8-byte IPv4 XOR-MAPPED-ADDRESS = 32 bytes
		resp := make([]byte, 32)
		binary.BigEndian.PutUint16(resp[0:2], stunBindingSuccessResponse)
		binary.BigEndian.PutUint16(resp[2:4], 12) // attribute total length
		copy(resp[4:8], cookieBytes[:])
		copy(resp[8:20], txID)

		// Attribute XOR-MAPPED-ADDRESS
		binary.BigEndian.PutUint16(resp[20:22], stunAttrXORMappedAddress)
		binary.BigEndian.PutUint16(resp[22:24], 8) // value length
		resp[24] = 0x00                            // reserved
		resp[25] = 0x01                            // IPv4 family
		binary.BigEndian.PutUint16(resp[26:28], xPort)
		for i := 0; i < 4; i++ {
			resp[28+i] = ip4[i] ^ cookieBytes[i]
		}
		return resp, true
	}

	ip16 := remote.IP.To16()
	if ip16 == nil {
		return nil, false
	}
	// 20-byte header + 4-byte attr header + 20-byte IPv6 XOR-MAPPED-ADDRESS = 44 bytes
	resp := make([]byte, 44)
	binary.BigEndian.PutUint16(resp[0:2], stunBindingSuccessResponse)
	binary.BigEndian.PutUint16(resp[2:4], 24) // attribute total length
	copy(resp[4:8], cookieBytes[:])
	copy(resp[8:20], txID)

	binary.BigEndian.PutUint16(resp[20:22], stunAttrXORMappedAddress)
	binary.BigEndian.PutUint16(resp[22:24], 20) // value length
	resp[24] = 0x00                             // reserved
	resp[25] = 0x02                             // IPv6 family
	binary.BigEndian.PutUint16(resp[26:28], xPort)

	var mask [16]byte
	copy(mask[0:4], cookieBytes[:])
	copy(mask[4:16], txID)
	for i := 0; i < 16; i++ {
		resp[28+i] = ip16[i] ^ mask[i]
	}
	return resp, true
}
