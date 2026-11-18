package probe

import (
	"context"
	"encoding/binary"
	"errors"
	"io"
	"net"
	"strings"
	"testing"
	"time"

	"github.com/xen0bit/veepin/sshmonadapter"
)

func TestRealIKEAndESPInMemory(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	result, err := sshmonadapter.SelfTest(ctx)
	if err != nil {
		t.Fatal(err)
	}
	if result.Handshakes != 2 || result.IKEMessages < 20 || !result.EncryptedRoundTrip || !result.WrongPSKRejected || !result.WrongPasswordRejected || !result.OverlappingAddressesIsolated || !result.ClosedChannelIsolated {
		t.Fatalf("incomplete result: %+v", result)
	}
}

// The fixture decrypts and authenticates every request at the gateway and
// encrypts every response. It uses no host sockets or networking configuration.
type encryptedFixture struct {
	pair      *sshmonadapter.MemoryPair
	responses chan []byte
	handle    func([]byte) [][]byte
}

func (f *encryptedFixture) Send(ctx context.Context, p []byte) error {
	sealed, err := f.pair.Client.Encapsulate(p, 4)
	if err != nil {
		return err
	}
	plain, _, err := f.pair.Gateway.Decapsulate(sealed)
	if err != nil {
		return err
	}
	for _, response := range f.handle(plain) {
		sealed, err = f.pair.Gateway.Encapsulate(response, 4)
		if err != nil {
			return err
		}
		plain, _, err = f.pair.Client.Decapsulate(sealed)
		if err != nil {
			return err
		}
		select {
		case f.responses <- plain:
		case <-ctx.Done():
			return ctx.Err()
		}
	}
	return nil
}

func (f *encryptedFixture) Receive(ctx context.Context) ([]byte, error) {
	select {
	case p := <-f.responses:
		return p, nil
	case <-ctx.Done():
		return nil, ctx.Err()
	}
}

func fixture(t *testing.T) *encryptedFixture {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	pair, err := sshmonadapter.NewMemoryPair(ctx, false, false)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(pair.Close)
	return &encryptedFixture{pair: pair, responses: make(chan []byte, 16)}
}

func TestICMPTraversesEncryptedPrivatePackets(t *testing.T) {
	f := fixture(t)
	src, dst := f.pair.Assigned, net.IPv4(10, 60, 0, 10)
	f.handle = func(p []byte) [][]byte {
		body, ok := payload4(p, src, dst, 1)
		if !ok || checksum(body) != 0 {
			t.Fatal("invalid outbound ICMP")
		}
		reply := append([]byte(nil), body...)
		reply[0] = 0
		reply[2] = 0
		reply[3] = 0
		binary.BigEndian.PutUint16(reply[2:], checksum(reply))
		// A valid packet from the wrong server must not count as a successful echo.
		return [][]byte{ipv4(net.IPv4(10, 60, 0, 99), src, 1, reply), ipv4(dst, src, 1, reply)}
	}
	ctx, cancel := context.WithTimeout(context.Background(), time.Second)
	defer cancel()
	if _, err := Ping(ctx, f, src, dst); err != nil {
		t.Fatal(err)
	}
}

func TestSSHIdentificationTraversesEncryptedPrivatePackets(t *testing.T) {
	f := fixture(t)
	src, dst := f.pair.Assigned, net.IPv4(10, 60, 0, 10)
	const serverSequence = 1000
	syns, acks := 0, 0
	f.handle = func(p []byte) [][]byte {
		body, ok := payload4(p, src, dst, 6)
		if !ok || tcpChecksum(src, dst, body) != 0 {
			t.Fatal("invalid outbound TCP")
		}
		local := binary.BigEndian.Uint16(body)
		seq := binary.BigEndian.Uint32(body[4:])
		ack := binary.BigEndian.Uint32(body[8:])
		if body[13]&0x02 != 0 {
			syns++
			return [][]byte{tcpSegment(dst, src, 22, local, serverSequence, seq+1, 0x12, nil)}
		}
		if body[13] == 0x10 && ack == serverSequence+1 {
			acks++
			if acks > 1 {
				return nil
			}
			// Include a checksum-valid wrong-source packet and out-of-order data.
			return [][]byte{
				tcpSegment(net.IPv4(10, 60, 0, 99), src, 22, local, serverSequence+1, seq, 0x18, []byte("SSH-2.0-Wrong\r\n")),
				tcpSegment(dst, src, 22, local, serverSequence+100, seq, 0x18, []byte("out of order")),
				tcpSegment(dst, src, 22, local, serverSequence+1, seq, 0x18, []byte("SSH-2.0-")),
			}
		}
		if body[13] == 0x10 && ack == serverSequence+1+8 {
			return [][]byte{tcpSegment(dst, src, 22, local, ack, seq, 0x18, []byte("SSHMonFixture\r\n"))}
		}
		return nil
	}
	ctx, cancel := context.WithTimeout(context.Background(), time.Second)
	defer cancel()
	result, err := TCPBanner(ctx, f, src, dst, 22)
	if err != nil {
		t.Fatal(err)
	}
	if !result.Connected || result.SSHBanner != "SSH-2.0-SSHMonFixture" || syns != 1 || acks == 0 {
		t.Fatalf("unexpected result: %+v", result)
	}
}

func TestTCPResetAndTimeoutDoNotClaimSSHLogin(t *testing.T) {
	for _, reset := range []bool{false, true} {
		t.Run(map[bool]string{false: "timeout", true: "reset"}[reset], func(t *testing.T) {
			f := fixture(t)
			src, dst := f.pair.Assigned, net.IPv4(10, 60, 0, 10)
			f.handle = func(p []byte) [][]byte {
				if !reset {
					return nil
				}
				b, ok := payload4(p, src, dst, 6)
				if !ok {
					return nil
				}
				return [][]byte{tcpSegment(dst, src, 22, binary.BigEndian.Uint16(b), 0, binary.BigEndian.Uint32(b[4:])+1, 0x14, nil)}
			}
			ctx, cancel := context.WithTimeout(context.Background(), 30*time.Millisecond)
			defer cancel()
			result, err := TCPBanner(ctx, f, src, dst, 22)
			if err == nil || result.Connected || result.SSHBanner != "" {
				t.Fatalf("false success: %+v %v", result, err)
			}
		})
	}
}

func TestDeviceCopiesAndClosesBlockedOperations(t *testing.T) {
	device := NewPacketDevice()
	ctx, cancel := context.WithTimeout(context.Background(), time.Second)
	defer cancel()
	pkt := []byte{1, 2, 3}
	if err := device.Send(ctx, pkt); err != nil {
		t.Fatal(err)
	}
	pkt[0] = 99
	buf := make([]byte, 16)
	if n, err := device.Read(buf); err != nil || n != 3 || buf[0] != 1 {
		t.Fatal("outbound packet aliased")
	}
	if _, err := device.Write(pkt); err != nil {
		t.Fatal(err)
	}
	pkt[0] = 77
	got, err := device.Receive(ctx)
	if err != nil || got[0] != 99 {
		t.Fatal("inbound packet aliased")
	}
	readDone := make(chan error, 1)
	go func() { _, err := device.Read(buf); readDone <- err }()
	_ = device.Close()
	_ = device.Close()
	select {
	case err := <-readDone:
		if !errors.Is(err, io.ErrClosedPipe) {
			t.Fatal(err)
		}
	case <-ctx.Done():
		t.Fatal("Read leaked")
	}
	if err := device.Send(ctx, pkt); !errors.Is(err, io.ErrClosedPipe) {
		t.Fatal("closed device accepted packet")
	}
}

func TestTruncatedCorruptAndFragmentedPacketsRejected(t *testing.T) {
	src, dst := net.IPv4(10, 0, 0, 1), net.IPv4(10, 0, 0, 2)
	for _, mutate := range []func([]byte) []byte{
		func(p []byte) []byte { return p[:10] },
		func(p []byte) []byte { p[10] ^= 1; return p },
		func(p []byte) []byte {
			p[6] = 0x20
			p[10] = 0
			p[11] = 0
			binary.BigEndian.PutUint16(p[10:], checksum(p[:20]))
			return p
		},
	} {
		p := mutate(ipv4(src, dst, 6, make([]byte, 20)))
		if _, ok := payload4(p, src, dst, 6); ok {
			t.Fatal("invalid packet accepted")
		}
	}
}

func TestProfileInputNeverEchoesSecrets(t *testing.T) {
	secret := "do-not-echo-this"
	_, err := ReadProfile("-", strings.NewReader(`{"password":"`+secret+`","unknown":"`+secret+`"}`))
	if err == nil || strings.Contains(err.Error(), secret) {
		t.Fatal("profile error exposed contents")
	}
	p := Profile{GroupPSK: secret, Password: "other-secret"}
	if got := p.Redact(errors.New(secret + " other-secret")); got != "[redacted] [redacted]" {
		t.Fatal(got)
	}
	if strings.Contains(p.String(), secret) {
		t.Fatal("profile string exposed credentials")
	}
}
