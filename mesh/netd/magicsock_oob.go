package netd

import (
	"errors"
	"net"
	"os"
	"strconv"
	"strings"
	"syscall"
	"time"

	"github.com/quic-go/quic-go"

	"sshmon/mesh/conn/bypass"
)

const (
	udpRelayTypeClientFrag         = byte(4)
	udpRelayTypeServerFrag         = byte(5)
	udpRelayMaxInnerPayload        = 1120 // caps outer IPv4/IPv6 SMUR UDP <= 1274B (< 1280B across PPPoE/GTP/VPN)
	udpRelayProbedInnerPayload     = 1200 // RFC 9000 minimum QUIC packet; unlocked per-endpoint after PMTU probe
	udpRelayMaxSinglePacketPayload = 1360 // max unfragmented inner DATA payload frame buffer
	udpRelayPMTUTag                = "PMTU"
	udpRelayPMTUFlagProbe          = byte(0x01)
	udpRelayPMTUFlagConfirm        = byte(0x02)
	udpRelayPMTUHeaderLen          = 7 // 4B "PMTU" + 2B capBE + 1B flags
	udpRelayPMTUConfirmMissedLimit = 2 // consecutive missed padded probes before reverting to 1120B
	udpRelayMaxFrags               = 8
	udpRelayMaxReassembled         = 4096

	relayZonePrefix = "sshmon-relay:"
	auxZoneMarker   = "#sshmon-aux:"
)

// relaySyntheticIP is a deterministic RFC 4193 ULA address paired with Zone="sshmon-relay:<nodeId>"
// so quic-go's OOBCapablePacketConn (which asserts *net.UDPAddr) carries Relay paths without panicking.
var relaySyntheticIP = net.IP{0xfd, 's', 's', 'h', 'm', 'o', 'n', 'r', 0, 0, 0, 0, 0, 0, 0, 1}

var _ quic.OOBCapablePacketConn = (*MagicSock)(nil)

func relayUDPAddr(nodeID string) *net.UDPAddr {
	ipCopy := make(net.IP, len(relaySyntheticIP))
	copy(ipCopy, relaySyntheticIP)
	return &net.UDPAddr{
		IP:   ipCopy,
		Port: 1,
		Zone: relayZonePrefix + nodeID,
	}
}

func extractRelayNodeID(addr net.Addr) (string, bool) {
	switch a := addr.(type) {
	case nil:
		return "", false
	case RelayAddr:
		if a.NodeID != "" {
			return a.NodeID, true
		}
	case *RelayAddr:
		if a != nil && a.NodeID != "" {
			return a.NodeID, true
		}
	case *net.UDPAddr:
		if a != nil && strings.HasPrefix(a.Zone, relayZonePrefix) {
			nid := strings.TrimPrefix(a.Zone, relayZonePrefix)
			if nid != "" {
				return nid, true
			}
		}
	}
	return "", false
}

func isRelayAddr(addr net.Addr) bool {
	_, ok := extractRelayNodeID(addr)
	return ok
}

func encodeAuxZone(origZone string, auxID uint64) string {
	return origZone + auxZoneMarker + strconv.FormatUint(auxID, 10)
}

func decodeAuxZone(zone string) (string, uint64, bool) {
	idx := strings.LastIndex(zone, auxZoneMarker)
	if idx < 0 {
		return zone, 0, false
	}
	idStr := zone[idx+len(auxZoneMarker):]
	id, err := strconv.ParseUint(idStr, 10, 64)
	if err != nil || id == 0 {
		return zone, 0, false
	}
	return zone[:idx], id, true
}

func (m *MagicSock) registerAuxSocket(aux *auxSocket) {
	if m == nil || aux == nil || aux.id == 0 {
		return
	}
	select {
	case <-aux.closed:
		return
	default:
	}
	m.auxByIDMu.Lock()
	if m.auxByID == nil {
		m.auxByID = make(map[uint64]*auxSocket)
	}
	select {
	case <-aux.closed:
		m.auxByIDMu.Unlock()
		return
	default:
	}
	m.auxByID[aux.id] = aux
	m.auxByIDMu.Unlock()
}

func (m *MagicSock) unregisterAuxSocket(auxID uint64) {
	if m == nil || auxID == 0 {
		return
	}
	m.auxByIDMu.Lock()
	delete(m.auxByID, auxID)
	m.auxByIDMu.Unlock()
}

func (m *MagicSock) lookupAuxByID(auxID uint64) *auxSocket {
	if m == nil || auxID == 0 {
		return nil
	}
	m.auxByIDMu.RLock()
	aux := m.auxByID[auxID]
	m.auxByIDMu.RUnlock()
	return aux
}

func (m *MagicSock) resolveAuxFromAddr(addr net.Addr) (*auxSocket, *net.UDPAddr, bool) {
	switch a := addr.(type) {
	case auxUDPAddr:
		return a.aux, a.UDP, true
	case *auxUDPAddr:
		if a != nil {
			return a.aux, a.UDP, true
		}
		return nil, nil, true
	case *net.UDPAddr:
		if a != nil {
			if origZone, id, ok := decodeAuxZone(a.Zone); ok {
				if aux := m.lookupAuxByID(id); aux != nil {
					ipCopy := make(net.IP, len(a.IP))
					copy(ipCopy, a.IP)
					return aux, &net.UDPAddr{IP: ipCopy, Port: a.Port, Zone: origZone}, true
				}
				// Address explicitly encodes an aux socket ID that was closed/evicted:
				// report isAux=true with nil aux so callers fail closed instead of falling
				// back to the primary UDP socket.
				return nil, nil, true
			}
		}
	}
	return nil, nil, false
}

func (m *MagicSock) toOOBUDPAddr(addr net.Addr) *net.UDPAddr {
	switch a := addr.(type) {
	case nil:
		return nil
	case RelayAddr:
		return relayUDPAddr(a.NodeID)
	case *RelayAddr:
		if a == nil {
			return nil
		}
		return relayUDPAddr(a.NodeID)
	case auxUDPAddr:
		if a.UDP == nil {
			return nil
		}
		if a.aux == nil {
			return canonicalizeUDPAddr(a.UDP)
		}
		m.registerAuxSocket(a.aux)
		norm := canonicalizeUDPAddr(a.UDP)
		norm.Zone = encodeAuxZone(norm.Zone, a.aux.id)
		return norm
	case *auxUDPAddr:
		if a == nil || a.UDP == nil {
			return nil
		}
		return m.toOOBUDPAddr(*a)
	case *net.UDPAddr:
		return a
	default:
		if ua, ok := parseLiteralUDPAddr(addr.String()); ok {
			return ua
		}
		return nil
	}
}

func (m *MagicSock) SyscallConn() (syscall.RawConn, error) {
	if m == nil || m.udpConn == nil {
		return nil, net.ErrClosed
	}
	return m.udpConn.SyscallConn()
}

func (m *MagicSock) dequeuePacketLocked() (rxPacket, error) {
	for {
		select {
		case <-m.closedCh:
			return rxPacket{}, net.ErrClosed
		default:
		}

		m.deadlineMu.Lock()
		dl := m.readDeadline
		m.deadlineMu.Unlock()

		var timeoutCh <-chan time.Time
		if !dl.IsZero() {
			wait := time.Until(dl)
			if wait <= 0 {
				return rxPacket{}, os.ErrDeadlineExceeded
			}
			select {
			case <-m.closedCh:
				return rxPacket{}, net.ErrClosed
			case pkt := <-m.incomingCh:
				return pkt, nil
			default:
			}
			if m.readTimer == nil {
				m.readTimer = time.NewTimer(wait)
			} else {
				if !m.readTimer.Stop() {
					select {
					case <-m.readTimer.C:
					default:
					}
				}
				m.readTimer.Reset(wait)
			}
			timeoutCh = m.readTimer.C
		}

		stopActiveTimer := func() {
			if timeoutCh != nil && m.readTimer != nil {
				if !m.readTimer.Stop() {
					select {
					case <-m.readTimer.C:
					default:
					}
				}
			}
		}

		select {
		case <-m.closedCh:
			stopActiveTimer()
			return rxPacket{}, net.ErrClosed
		case pkt := <-m.incomingCh:
			stopActiveTimer()
			return pkt, nil
		case <-timeoutCh:
			return rxPacket{}, os.ErrDeadlineExceeded
		case <-m.deadlineWake:
			stopActiveTimer()
		}
	}
}

func (m *MagicSock) ReadMsgUDP(b, oob []byte) (n, oobn, flags int, addr *net.UDPAddr, err error) {
	m.readMu.Lock()
	pkt, err := m.dequeuePacketLocked()
	m.readMu.Unlock()
	if err != nil {
		return 0, 0, 0, nil, err
	}
	n = copy(b, pkt.data)
	if pkt.oobLen > 0 && len(oob) > 0 {
		oobn = copy(oob, pkt.oob[:pkt.oobLen])
	}
	addr = m.toOOBUDPAddr(pkt.addr)
	pkt.release()
	return n, oobn, 0, addr, nil
}

func (m *MagicSock) WriteMsgUDP(b, oob []byte, addr *net.UDPAddr) (int, int, error) {
	select {
	case <-m.closedCh:
		return 0, 0, net.ErrClosed
	default:
	}
	if addr == nil {
		return 0, 0, errors.New("nil udp destination")
	}

	if nodeID, ok := extractRelayNodeID(addr); ok {
		gsoSize := int(parseUDPSegmentSizeFromOOB(oob))
		if gsoSize > 0 && len(b) > gsoSize {
			for off := 0; off < len(b); off += gsoSize {
				end := off + gsoSize
				if end > len(b) {
					end = len(b)
				}
				if err := m.writeRelayPacket(nodeID, b[off:end]); err != nil {
					return 0, 0, err
				}
			}
			return len(b), len(oob), nil
		}
		if err := m.writeRelayPacket(nodeID, b); err != nil {
			return 0, 0, err
		}
		return len(b), len(oob), nil
	}

	if m.relayOnly {
		return 0, 0, errDirectDisabled
	}
	if aux, realUDP, isAux := m.resolveAuxFromAddr(addr); isAux {
		if aux == nil || realUDP == nil {
			return 0, 0, bypass.RouteUnavailable(bypass.EgressMeshPeer, "aux socket closed or superseded", nil)
		}
		if err := m.checkAuxUDPWrite(aux, realUDP, bypass.EgressMeshPeer); err != nil {
			return 0, 0, err
		}
		cleanOOB := filterNonPktInfoOOB(oob)
		return writeConnMsgUDP(aux.conn, b, cleanOOB, normalizeUDPAddrForIPv4Socket(aux.ipv4Only, realUDP))
	}

	return m.writePrimaryMsgUDP(b, oob, addr)
}

func (m *MagicSock) writePrimaryMsgUDP(b, oob []byte, dst *net.UDPAddr) (int, int, error) {
	isV4 := len(dst.IP) == net.IPv4len || dst.IP.To4() != nil
	useV6 := !isV4 && m.udp6Conn != nil
	if err := m.checkPrimaryUDPWrite(dst, useV6, bypass.EgressMeshPeer); err != nil {
		return 0, 0, err
	}
	if useV6 {
		cleanOOB := filterNonPktInfoOOB(oob)
		n, oobn, err := writeConnMsgUDP(m.udp6Conn, b, cleanOOB, dst)
		if m.boundIfIdx6.Load() > 0 {
			if trip, reason := m.bypassGuard6.OnSendResult(dst, err, false); trip {
				m.tripBypassGuard(true, reason)
			}
		}
		return n, oobn, err
	}

	outOOB := oob
	if m.boundIfIdx4.Load() > 0 {
		outOOB = filterNonPktInfoOOB(oob)
	}
	n, oobn, err := writeConnMsgUDP(m.udpConn, b, outOOB, normalizeUDPAddrForIPv4Socket(m.udpConnIPv4Only, dst))
	if m.boundIfIdx4.Load() > 0 {
		if trip, reason := m.bypassGuard4.OnSendResult(dst, err, false); trip {
			m.tripBypassGuard(false, reason)
		}
	}
	return n, oobn, err
}
