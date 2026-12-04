//go:build darwin || linux || freebsd

package netd

import (
	"encoding/binary"
	"net"
	"runtime"
	"unsafe"

	"golang.org/x/net/ipv4"
	"golang.org/x/sys/unix"
)

const linuxUDPSegmentCmsgType = 103

// ReadBatch satisfies quic-go's internal batchConn interface so quic-go reads demuxed QUIC packets
// (and their ECN/PKTINFO OOB control messages) from MagicSock instead of unwrapping SyscallConn()
// and bypassing STUN / Disco / SMUR / IPv6 / aux-socket demultiplexing.
func (m *MagicSock) ReadBatch(ms []ipv4.Message, _ int) (int, error) {
	if len(ms) == 0 {
		return 0, nil
	}
	m.readMu.Lock()
	defer m.readMu.Unlock()

	first, err := m.dequeuePacketLocked()
	if err != nil {
		return 0, err
	}
	m.populateBatchMessage(&ms[0], first)
	count := 1

	for count < len(ms) {
		select {
		case pkt := <-m.incomingCh:
			m.populateBatchMessage(&ms[count], pkt)
			count++
		default:
			return count, nil
		}
	}
	return count, nil
}

func (m *MagicSock) populateBatchMessage(dst *ipv4.Message, pkt rxPacket) {
	if len(dst.Buffers) > 0 && len(dst.Buffers[0]) > 0 {
		dst.N = copy(dst.Buffers[0], pkt.data)
	} else {
		dst.N = 0
	}
	if pkt.oobLen > 0 && len(dst.OOB) > 0 {
		dst.NN = copy(dst.OOB, pkt.oob[:pkt.oobLen])
	} else {
		dst.NN = 0
	}
	dst.Flags = 0
	dst.Addr = m.toOOBUDPAddr(pkt.addr)
	pkt.release()
}

func readConnMsgUDP(conn *net.UDPConn, buf, oob []byte) (int, int, *net.UDPAddr, error) {
	n, oobn, _, src, err := conn.ReadMsgUDP(buf, oob)
	return n, oobn, src, err
}

func writeConnMsgUDP(conn *net.UDPConn, b, oob []byte, dst *net.UDPAddr) (int, int, error) {
	return conn.WriteMsgUDP(b, oob, dst)
}

func isKeptNonPktInfoCmsg(level, typ int32) bool {
	if level == unix.IPPROTO_IP && typ == unix.IP_TOS {
		return true
	}
	if level == unix.IPPROTO_IPV6 && typ == unix.IPV6_TCLASS {
		return true
	}
	if runtime.GOOS == "linux" && level == unix.IPPROTO_UDP && typ == linuxUDPSegmentCmsgType {
		return true
	}
	return false
}

// filterNonPktInfoOOB retains ECN (IP_TOS / IPV6_TCLASS) and Linux GSO (UDP_SEGMENT) control
// messages while stripping socket-specific IP_PKTINFO / IPV6_PKTINFO headers when routing via
// IP_BOUND_IF TUN-bypass, secondary IPv6 socket, or Birthday auxiliary sockets.
func filterNonPktInfoOOB(oob []byte) []byte {
	if len(oob) == 0 {
		return nil
	}
	allKept := true
	rem := oob
	for len(rem) > 0 {
		hdr, _, next, err := unix.ParseOneSocketControlMessage(rem)
		if err != nil {
			return nil
		}
		if !isKeptNonPktInfoCmsg(hdr.Level, hdr.Type) {
			allKept = false
			break
		}
		rem = next
	}
	if allKept {
		return oob
	}

	var out []byte
	rem = oob
	for len(rem) > 0 {
		hdr, body, next, err := unix.ParseOneSocketControlMessage(rem)
		if err != nil {
			return nil
		}
		if isKeptNonPktInfoCmsg(hdr.Level, hdr.Type) {
			start := len(out)
			out = append(out, make([]byte, unix.CmsgSpace(len(body)))...)
			ch := (*unix.Cmsghdr)(unsafe.Pointer(&out[start]))
			ch.Level = hdr.Level
			ch.Type = hdr.Type
			ch.SetLen(unix.CmsgLen(len(body)))
			copy(out[start+unix.CmsgSpace(0):], body)
		}
		rem = next
	}
	return out
}

func parseUDPSegmentSizeFromOOB(oob []byte) uint16 {
	if runtime.GOOS != "linux" || len(oob) == 0 {
		return 0
	}
	rem := oob
	for len(rem) > 0 {
		hdr, body, next, err := unix.ParseOneSocketControlMessage(rem)
		if err != nil {
			return 0
		}
		if hdr.Level == unix.IPPROTO_UDP && hdr.Type == linuxUDPSegmentCmsgType && len(body) >= 2 {
			return binary.NativeEndian.Uint16(body[:2])
		}
		rem = next
	}
	return 0
}
