package netd

import (
	"bytes"
	"context"
	"crypto/rand"
	"encoding/binary"
	"errors"
	"fmt"
	"net"
	"net/netip"
	"time"
)

const (
	pcpStepTimeout        = 350 * time.Millisecond
	natPMPStepTimeout     = 400 * time.Millisecond
	udpDeleteStepTimeout  = 450 * time.Millisecond
	maxUDPMismatchedReads = 32
)

type udpPacketVerdict int

const (
	udpPacketIgnore udpPacketVerdict = iota
	udpPacketRejected
	udpPacketAccepted
	udpPacketZeroLease
	udpPacketAnomalous
)

// readUDPCreateWithConvergence reads UDP responses for an already-sent create request.
// It ignores uncorrelated/mismatched packets, validates correlation BEFORE error codes,
// and if pc.seal() fires during or before the initial stepTimeout, extends the read
// deadline through pc.convergenceDeadline() so late router commits settle before delete.
func readUDPCreateWithConvergence(
	pc *probeControl,
	conn net.Conn,
	stepTimeout time.Duration,
	inspect func(pkt []byte) (udpPacketVerdict, error),
) (udpPacketVerdict, error) {
	stopCreate := context.AfterFunc(pc.createCtx, func() { _ = conn.SetDeadline(time.Now()) })
	defer stopCreate()

	fallbackEnd := time.Now().Add(stepTimeout)
	buf := make([]byte, 128)
	var (
		lastMismatchErr error
		mismatches      int
	)

	for {
		dl := fallbackEnd
		if convEnd, sealed := pc.convergenceDeadline(); sealed {
			dl = convEnd
		}
		if ctxDL, ok := pc.createCtx.Deadline(); ok && ctxDL.Before(dl) {
			dl = ctxDL
		}
		if !time.Now().Before(dl) {
			if lastMismatchErr != nil {
				return udpPacketIgnore, lastMismatchErr
			}
			if err := pc.createCtx.Err(); err != nil {
				return udpPacketIgnore, err
			}
			return udpPacketIgnore, context.DeadlineExceeded
		}

		_ = conn.SetReadDeadline(dl)
		n, err := conn.Read(buf)
		if err != nil {
			if isDefiniteUDPUnreachable(err) {
				return udpPacketRejected, err
			}
			if ne, ok := err.(net.Error); ok && ne.Timeout() {
				if pc.createCtx.Err() == nil {
					if convEnd, sealed := pc.convergenceDeadline(); sealed && time.Now().Before(convEnd) {
						continue
					}
				}
				if lastMismatchErr != nil {
					return udpPacketIgnore, lastMismatchErr
				}
			}
			return udpPacketIgnore, err
		}

		verdict, perr := inspect(buf[:n])
		if verdict == udpPacketIgnore {
			lastMismatchErr = perr
			mismatches++
			if mismatches >= maxUDPMismatchedReads {
				return udpPacketIgnore, lastMismatchErr
			}
			continue
		}
		return verdict, perr
	}
}

func readUDPDeleteWithCorrelation(
	ctx context.Context,
	conn net.Conn,
	inspect func(pkt []byte) (udpPacketVerdict, error),
) error {
	stop := context.AfterFunc(ctx, func() { _ = conn.SetDeadline(time.Now()) })
	defer stop()

	dl := boundedDeadline(ctx, udpDeleteStepTimeout)
	_ = conn.SetReadDeadline(dl)
	buf := make([]byte, 128)
	var (
		lastMismatchErr error
		mismatches      int
	)
	for {
		n, err := conn.Read(buf)
		if err != nil {
			if lastMismatchErr != nil {
				return lastMismatchErr
			}
			return err
		}
		verdict, perr := inspect(buf[:n])
		if verdict == udpPacketIgnore {
			lastMismatchErr = perr
			mismatches++
			if mismatches >= maxUDPMismatchedReads {
				return lastMismatchErr
			}
			continue
		}
		return perr
	}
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

// inspectPCPHeader validates full correlation (length, version, opcode, nonce,
// UDP protocol=17, internalPort) BEFORE evaluating result code so stray error
// packets for unrelated ports/protocols cannot falsely cancel cleanup ownership.
func inspectPCPHeader(resp []byte, expectedNonce [12]byte, expectedInternalPort uint16, opLabel string) (uint32, udpPacketVerdict, error) {
	if len(resp) < 60 {
		return 0, udpPacketIgnore, fmt.Errorf("pcp %s response too short", opLabel)
	}
	if resp[0] != 2 || resp[1] != 0x81 {
		return 0, udpPacketIgnore, fmt.Errorf("unexpected pcp %s header ver=%d op=0x%02x", opLabel, resp[0], resp[1])
	}
	if !bytes.Equal(resp[24:36], expectedNonce[:]) {
		return 0, udpPacketIgnore, fmt.Errorf("pcp %s nonce mismatch", opLabel)
	}
	if resp[36] != 17 {
		return 0, udpPacketIgnore, fmt.Errorf("pcp %s protocol mismatch got=%d want=17", opLabel, resp[36])
	}
	if intPort := binary.BigEndian.Uint16(resp[40:42]); intPort != expectedInternalPort {
		return 0, udpPacketIgnore, fmt.Errorf("pcp %s internal port mismatch got=%d want=%d", opLabel, intPort, expectedInternalPort)
	}
	if resp[3] != 0 {
		return 0, udpPacketRejected, fmt.Errorf("pcp %s result error code %d", opLabel, resp[3])
	}
	return binary.BigEndian.Uint32(resp[4:8]), udpPacketAccepted, nil
}

func inspectPCPMapResponse(resp []byte, expectedNonce [12]byte, expectedInternalPort uint16) (netip.AddrPort, uint32, udpPacketVerdict, error) {
	lifetime, verdict, err := inspectPCPHeader(resp, expectedNonce, expectedInternalPort, "map")
	if err != nil {
		return netip.AddrPort{}, 0, verdict, err
	}
	if lifetime == 0 {
		return netip.AddrPort{}, 0, udpPacketZeroLease, fmt.Errorf("%w: pcp returned zero lease lifetime", ErrPermanentLeaseRejected)
	}
	extPort := binary.BigEndian.Uint16(resp[42:44])
	var ip16 [16]byte
	copy(ip16[:], resp[44:60])
	extIP := netip.AddrFrom16(ip16).Unmap()
	if !extIP.IsValid() || !extIP.Is4() || extIP.IsUnspecified() || extPort == 0 {
		return netip.AddrPort{}, 0, udpPacketAnomalous, errors.New("pcp returned invalid external address")
	}
	return netip.AddrPortFrom(extIP, extPort), lifetime, udpPacketAccepted, nil
}

func inspectPCPDeleteResponse(resp []byte, expectedNonce [12]byte, expectedInternalPort uint16) (udpPacketVerdict, error) {
	lifetime, verdict, err := inspectPCPHeader(resp, expectedNonce, expectedInternalPort, "delete")
	if err != nil {
		return verdict, err
	}
	if lifetime != 0 {
		return udpPacketAnomalous, fmt.Errorf("pcp delete returned non-zero lifetime %d", lifetime)
	}
	return udpPacketAccepted, nil
}

func (pm *PortMapper) mapPCP(pc *probeControl, gw, localIP netip.Addr, prev *PortMapping) (PortMapping, mapAttemptOutcome, bool, error) {
	if !localIP.IsValid() || !localIP.Is4() {
		return PortMapping{}, mapOutcomeRejected, false, errors.New("no local ipv4 for pcp")
	}
	if err := pc.discoveryCtx.Err(); err != nil {
		return PortMapping{}, mapOutcomeRejected, false, err
	}
	conn, err := pm.dialUDP(localIP, gw)
	if err != nil {
		return PortMapping{}, mapOutcomeRejected, false, err
	}
	defer conn.Close()

	var nonce [12]byte
	if prev != nil && prev.Protocol == "pcp" && prev.gatewayIP == gw && prev.localIP == localIP && prev.InternalPort == pm.localPort {
		nonce = prev.pcpNonce
	} else if _, err := rand.Read(nonce[:]); err != nil {
		return PortMapping{}, mapOutcomeRejected, false, err
	}

	req := buildPCPMapRequest(localIP, nonce, pm.localPort, pm.localPort, defaultPortMapLeaseSeconds)
	candidate := PortMapping{
		Protocol:     "pcp",
		InternalPort: pm.localPort,
		gatewayIP:    gw.Unmap(),
		pcpNonce:     nonce,
		localIP:      localIP.Unmap(),
	}

	if err := pc.discoveryCtx.Err(); err != nil {
		return PortMapping{}, mapOutcomeRejected, false, err
	}
	_ = conn.SetWriteDeadline(boundedDeadline(pc.createCtx, pcpStepTimeout))
	if _, err := conn.Write(req); err != nil {
		return PortMapping{}, mapOutcomeRejected, false, err
	}

	var (
		ext   netip.AddrPort
		lease uint32
	)
	verdict, err := readUDPCreateWithConvergence(pc, conn, pcpStepTimeout, func(pkt []byte) (udpPacketVerdict, error) {
		var v udpPacketVerdict
		var perr error
		ext, lease, v, perr = inspectPCPMapResponse(pkt, nonce, pm.localPort)
		return v, perr
	})
	switch verdict {
	case udpPacketAccepted:
		candidate.ExternalAddr = ext
		candidate.LeaseSeconds = lease
		candidate.ObtainedAt = time.Now()
		candidate.IsGlobalIP = isGlobalRoutableIPv4(ext.Addr())
		return candidate, mapOutcomeConfirmed, false, nil
	case udpPacketRejected:
		return PortMapping{}, mapOutcomeRejected, false, err
	case udpPacketZeroLease:
		return candidate, mapOutcomeUncertain, false, err
	default:
		// Timeout, transport error, uncorrelated/malformed packets, or anomalous zero-IP:
		// never publish and preserve unconverged=true for teardown.
		return candidate, mapOutcomeUncertain, true, err
	}
}

func (pm *PortMapper) deletePCP(ctx context.Context, m *PortMapping) error {
	if !m.gatewayIP.IsValid() || !m.localIP.IsValid() {
		return errors.New("missing pcp teardown metadata")
	}
	conn, err := pm.dialUDP(m.localIP, m.gatewayIP)
	if err != nil {
		return err
	}
	defer conn.Close()

	_ = conn.SetWriteDeadline(boundedDeadline(ctx, udpDeleteStepTimeout))
	req := buildPCPMapRequest(m.localIP, m.pcpNonce, m.InternalPort, 0, 0)
	if _, err := conn.Write(req); err != nil {
		return err
	}
	return readUDPDeleteWithCorrelation(ctx, conn, func(pkt []byte) (udpPacketVerdict, error) {
		return inspectPCPDeleteResponse(pkt, m.pcpNonce, m.InternalPort)
	})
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
	if resCode := binary.BigEndian.Uint16(resp[2:4]); resCode != 0 {
		return netip.Addr{}, fmt.Errorf("nat-pmp error code %d", resCode)
	}
	ip := netip.AddrFrom4([4]byte{resp[8], resp[9], resp[10], resp[11]})
	if !ip.IsValid() || ip.IsUnspecified() {
		return netip.Addr{}, errors.New("nat-pmp returned unspecified ip")
	}
	return ip, nil
}

// inspectNATPMPHeader validates correlation (length, version, opcode, internalPort)
// BEFORE evaluating result code so error replies for another internal port are ignored.
func inspectNATPMPHeader(resp []byte, expectedInternalPort uint16, opLabel string) (uint16, uint32, udpPacketVerdict, error) {
	if len(resp) < 16 {
		return 0, 0, udpPacketIgnore, fmt.Errorf("nat-pmp %s response too short", opLabel)
	}
	if resp[0] != 0 || resp[1] != 129 {
		return 0, 0, udpPacketIgnore, fmt.Errorf("unexpected nat-pmp %s response header", opLabel)
	}
	if intPort := binary.BigEndian.Uint16(resp[8:10]); intPort != expectedInternalPort {
		return 0, 0, udpPacketIgnore, fmt.Errorf("nat-pmp %s internal port mismatch got=%d want=%d", opLabel, intPort, expectedInternalPort)
	}
	if resCode := binary.BigEndian.Uint16(resp[2:4]); resCode != 0 {
		return 0, 0, udpPacketRejected, fmt.Errorf("nat-pmp %s error code %d", opLabel, resCode)
	}
	extPort := binary.BigEndian.Uint16(resp[10:12])
	lease := binary.BigEndian.Uint32(resp[12:16])
	return extPort, lease, udpPacketAccepted, nil
}

func inspectNATPMPMapResponse(resp []byte, expectedInternalPort uint16) (uint16, uint32, udpPacketVerdict, error) {
	extPort, lease, verdict, err := inspectNATPMPHeader(resp, expectedInternalPort, "map")
	if err != nil {
		return 0, 0, verdict, err
	}
	if lease == 0 {
		return 0, 0, udpPacketZeroLease, fmt.Errorf("%w: nat-pmp returned zero lease lifetime", ErrPermanentLeaseRejected)
	}
	if extPort == 0 {
		return 0, 0, udpPacketAnomalous, errors.New("nat-pmp assigned port 0")
	}
	return extPort, lease, udpPacketAccepted, nil
}

func inspectNATPMPDeleteResponse(resp []byte, expectedInternalPort uint16) (udpPacketVerdict, error) {
	_, lease, verdict, err := inspectNATPMPHeader(resp, expectedInternalPort, "delete")
	if err != nil {
		return verdict, err
	}
	if lease != 0 {
		return udpPacketAnomalous, fmt.Errorf("nat-pmp delete returned non-zero lease %d", lease)
	}
	return udpPacketAccepted, nil
}

func (pm *PortMapper) mapNATPMP(pc *probeControl, gw, localIP netip.Addr) (PortMapping, mapAttemptOutcome, bool, error) {
	if !localIP.IsValid() || !localIP.Is4() {
		return PortMapping{}, mapOutcomeRejected, false, errors.New("no local ipv4 for nat-pmp")
	}
	if err := pc.discoveryCtx.Err(); err != nil {
		return PortMapping{}, mapOutcomeRejected, false, err
	}
	conn, err := pm.dialUDP(localIP, gw)
	if err != nil {
		return PortMapping{}, mapOutcomeRejected, false, err
	}
	defer conn.Close()

	// Step 1: Query External Address (op 0, read-only; governed by discoveryCtx).
	stopDisc := context.AfterFunc(pc.discoveryCtx, func() { _ = conn.SetDeadline(time.Now()) })
	_ = conn.SetDeadline(boundedDeadline(pc.discoveryCtx, natPMPStepTimeout))
	if _, err := conn.Write([]byte{0, 0}); err != nil {
		stopDisc()
		return PortMapping{}, mapOutcomeRejected, false, err
	}
	buf := make([]byte, 64)
	n, err := conn.Read(buf)
	stopDisc()
	if err != nil {
		return PortMapping{}, mapOutcomeRejected, false, err
	}
	extIP, err := parseNATPMPPublicAddrResponse(buf[:n])
	if err != nil {
		return PortMapping{}, mapOutcomeRejected, false, err
	}

	// Step 2: Request UDP Port Mapping (op 1, finite lease; once written, governed by convergence wait).
	if err := pc.discoveryCtx.Err(); err != nil {
		return PortMapping{}, mapOutcomeRejected, false, err
	}
	req := buildNATPMPMapRequest(pm.localPort, pm.localPort, defaultPortMapLeaseSeconds)
	candidate := PortMapping{
		Protocol:     "natpmp",
		ExternalAddr: netip.AddrPortFrom(extIP, pm.localPort),
		InternalPort: pm.localPort,
		gatewayIP:    gw.Unmap(),
		localIP:      localIP.Unmap(),
	}

	_ = conn.SetWriteDeadline(boundedDeadline(pc.createCtx, natPMPStepTimeout))
	if _, err := conn.Write(req); err != nil {
		return PortMapping{}, mapOutcomeRejected, false, err
	}

	var (
		extPort uint16
		lease   uint32
	)
	verdict, err := readUDPCreateWithConvergence(pc, conn, natPMPStepTimeout, func(pkt []byte) (udpPacketVerdict, error) {
		var v udpPacketVerdict
		var perr error
		extPort, lease, v, perr = inspectNATPMPMapResponse(pkt, pm.localPort)
		return v, perr
	})
	switch verdict {
	case udpPacketAccepted:
		candidate.ExternalAddr = netip.AddrPortFrom(extIP, extPort)
		candidate.LeaseSeconds = lease
		candidate.ObtainedAt = time.Now()
		candidate.IsGlobalIP = isGlobalRoutableIPv4(extIP)
		return candidate, mapOutcomeConfirmed, false, nil
	case udpPacketRejected:
		return PortMapping{}, mapOutcomeRejected, false, err
	case udpPacketZeroLease:
		return candidate, mapOutcomeUncertain, false, err
	default:
		return candidate, mapOutcomeUncertain, true, err
	}
}

func (pm *PortMapper) deleteNATPMP(ctx context.Context, m *PortMapping) error {
	if !m.gatewayIP.IsValid() || !m.localIP.IsValid() {
		return errors.New("missing nat-pmp teardown metadata")
	}
	conn, err := pm.dialUDP(m.localIP, m.gatewayIP)
	if err != nil {
		return err
	}
	defer conn.Close()

	_ = conn.SetWriteDeadline(boundedDeadline(ctx, udpDeleteStepTimeout))
	if _, err := conn.Write(buildNATPMPMapRequest(m.InternalPort, 0, 0)); err != nil {
		return err
	}
	return readUDPDeleteWithCorrelation(ctx, conn, func(pkt []byte) (udpPacketVerdict, error) {
		return inspectNATPMPDeleteResponse(pkt, m.InternalPort)
	})
}
