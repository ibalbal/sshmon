package probe

import (
	"context"
	"crypto/rand"
	"encoding/binary"
	"errors"
	"fmt"
	"net"
	"strings"
	"time"
)

type Packets interface {
	Send(context.Context, []byte) error
	Receive(context.Context) ([]byte, error)
}

func checksum(p []byte) uint16 {
	var sum uint32
	for len(p) > 1 {
		sum += uint32(binary.BigEndian.Uint16(p))
		p = p[2:]
	}
	if len(p) > 0 {
		sum += uint32(p[0]) << 8
	}
	for sum>>16 != 0 {
		sum = (sum & 65535) + (sum >> 16)
	}
	return ^uint16(sum)
}

func ipv4(src, dst net.IP, protocol byte, payload []byte) []byte {
	p := make([]byte, 20+len(payload))
	p[0] = 0x45
	p[8] = 64
	p[9] = protocol
	binary.BigEndian.PutUint16(p[2:4], uint16(len(p)))
	copy(p[12:16], src.To4())
	copy(p[16:20], dst.To4())
	binary.BigEndian.PutUint16(p[10:12], checksum(p[:20]))
	copy(p[20:], payload)
	return p
}

func payload4(p []byte, src, dst net.IP, protocol byte) ([]byte, bool) {
	if len(p) < 20 || p[0]>>4 != 4 || p[9] != protocol {
		return nil, false
	}
	n := int(p[0]&15) * 4
	total := int(binary.BigEndian.Uint16(p[2:4]))
	if n < 20 || n > len(p) || total < n || total > len(p) || checksum(p[:n]) != 0 {
		return nil, false
	}
	if binary.BigEndian.Uint16(p[6:8])&0x3fff != 0 {
		return nil, false
	}
	if !net.IP(p[12:16]).Equal(src) || !net.IP(p[16:20]).Equal(dst) {
		return nil, false
	}
	return p[n:total], true
}

func Ping(ctx context.Context, wire Packets, src, dst net.IP) (time.Duration, error) {
	if src.To4() == nil || dst.To4() == nil {
		return 0, errors.New("IPv4 target required")
	}
	req := make([]byte, 32)
	req[0] = 8
	if _, err := rand.Read(req[4:]); err != nil {
		return 0, err
	}
	binary.BigEndian.PutUint16(req[2:4], checksum(req))
	start := time.Now()
	if err := wire.Send(ctx, ipv4(src, dst, 1, req)); err != nil {
		return 0, err
	}
	for {
		p, err := wire.Receive(ctx)
		if err != nil {
			return 0, err
		}
		body, ok := payload4(p, dst, src, 1)
		if !ok || len(body) != len(req) || body[0] != 0 || body[1] != 0 || checksum(body) != 0 {
			continue
		}
		if string(body[4:]) == string(req[4:]) {
			return time.Since(start), nil
		}
	}
}

func tcpSegment(src, dst net.IP, local, remote uint16, seq, ack uint32, flags byte, body []byte) []byte {
	p := make([]byte, 20+len(body))
	binary.BigEndian.PutUint16(p, local)
	binary.BigEndian.PutUint16(p[2:], remote)
	binary.BigEndian.PutUint32(p[4:], seq)
	binary.BigEndian.PutUint32(p[8:], ack)
	p[12] = 0x50
	p[13] = flags
	binary.BigEndian.PutUint16(p[14:], 4096)
	copy(p[20:], body)
	binary.BigEndian.PutUint16(p[16:], tcpChecksum(src, dst, p))
	return ipv4(src, dst, 6, p)
}

func tcpChecksum(src, dst net.IP, p []byte) uint16 {
	pseudo := make([]byte, 12+len(p))
	copy(pseudo, src.To4())
	copy(pseudo[4:], dst.To4())
	pseudo[9] = 6
	binary.BigEndian.PutUint16(pseudo[10:], uint16(len(p)))
	copy(pseudo[12:], p)
	return checksum(pseudo)
}

type TCPResult struct {
	Connected bool   `json:"connected"`
	SSHBanner string `json:"ssh_banner,omitempty"`
}

// TCPBanner is a bounded service probe, NOT a general TCP stack or SSH client.
// It establishes one IPv4 connection, reads an SSH identification line and resets
// it. User data, terminal traffic, DNS, fragmentation and TCP options are outside
// this probe. A production net.Conn must come from a real private TCP/IP stack.
func TCPBanner(ctx context.Context, wire Packets, src, dst net.IP, port uint16) (TCPResult, error) {
	if src.To4() == nil || dst.To4() == nil || port == 0 {
		return TCPResult{}, errors.New("IPv4 target and nonzero TCP port required")
	}
	var random [6]byte
	if _, err := rand.Read(random[:]); err != nil {
		return TCPResult{}, err
	}
	local := uint16(32768) + binary.BigEndian.Uint16(random[:2])%28232
	initial := binary.BigEndian.Uint32(random[2:])
	next := initial + 1
	var expected uint32
	connected := false
	defer func() {
		if connected {
			cleanup, cancel := context.WithTimeout(context.Background(), 100*time.Millisecond)
			defer cancel()
			_ = wire.Send(cleanup, tcpSegment(src, dst, local, port, next, expected, 0x14, nil))
		}
	}()
	syn := tcpSegment(src, dst, local, port, initial, 0, 0x02, nil)
	if err := wire.Send(ctx, syn); err != nil {
		return TCPResult{}, err
	}
	retries := 0
	retryAt := time.Now().Add(500 * time.Millisecond)
	identification := ""
	for {
		readCtx := ctx
		cancel := func() {}
		if !connected {
			readCtx, cancel = context.WithDeadline(ctx, retryAt)
		}
		p, err := wire.Receive(readCtx)
		cancel()
		if err != nil {
			if !connected && ctx.Err() == nil && errors.Is(err, context.DeadlineExceeded) && retries < 3 {
				retries++
				retryAt = time.Now().Add(time.Duration(1<<retries) * 500 * time.Millisecond)
				if e := wire.Send(ctx, syn); e != nil {
					return TCPResult{}, e
				}
				continue
			}
			return TCPResult{Connected: connected}, err
		}
		body, ok := payload4(p, dst, src, 6)
		if !ok || len(body) < 20 || binary.BigEndian.Uint16(body) != port || binary.BigEndian.Uint16(body[2:]) != local || tcpChecksum(dst, src, body) != 0 {
			continue
		}
		n := int(body[12]>>4) * 4
		if n < 20 || n > len(body) {
			continue
		}
		flags := body[13]
		seq := binary.BigEndian.Uint32(body[4:])
		ack := binary.BigEndian.Uint32(body[8:])
		if flags&0x10 == 0 || ack != next {
			continue
		}
		if flags&0x04 != 0 {
			return TCPResult{Connected: connected}, errors.New("target reset the TCP connection")
		}
		if !connected {
			if flags&0x02 == 0 {
				continue
			}
			expected = seq + 1
			connected = true
			if err := wire.Send(ctx, tcpSegment(src, dst, local, port, next, expected, 0x10, nil)); err != nil {
				return TCPResult{Connected: true}, err
			}
			// A TCP peer may put data in SYN-ACK. Account for the SYN sequence octet.
			seq++
		} else if flags&0x02 != 0 {
			_ = wire.Send(ctx, tcpSegment(src, dst, local, port, next, expected, 0x10, nil))
			continue
		}
		data := body[n:]
		if seq != expected {
			_ = wire.Send(ctx, tcpSegment(src, dst, local, port, next, expected, 0x10, nil))
			continue
		}
		if len(data) > 0 {
			if len(identification)+len(data) > 4096 {
				return TCPResult{Connected: true}, errors.New("SSH identification exceeds probe limit")
			}
			identification += string(data)
			expected += uint32(len(data))
			if err := wire.Send(ctx, tcpSegment(src, dst, local, port, next, expected, 0x10, nil)); err != nil {
				return TCPResult{Connected: true}, err
			}
			for _, line := range strings.Split(identification, "\n") {
				if strings.HasPrefix(line, "SSH-") && strings.Contains(identification, line+"\n") {
					line = strings.TrimSuffix(line, "\r")
					if len(line) > 255 {
						return TCPResult{Connected: true}, errors.New("invalid SSH identification length")
					}
					return TCPResult{Connected: true, SSHBanner: line}, nil
				}
			}
		}
		if flags&0x01 != 0 {
			return TCPResult{Connected: true}, fmt.Errorf("target closed before sending an SSH identification")
		}
	}
}
