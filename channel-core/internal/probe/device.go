package probe

import (
	"context"
	"errors"
	"io"
	"sync"
)

// PacketDevice is an in-memory boundary for a future private TCP/IP stack.
// No OS interface, route, DNS, proxy or VPN configuration is created.
type PacketDevice struct {
	outbound chan []byte
	inbound  chan []byte
	done     chan struct{}
	once     sync.Once
}

func NewPacketDevice() *PacketDevice {
	return &PacketDevice{outbound: make(chan []byte, 64), inbound: make(chan []byte, 64), done: make(chan struct{})}
}

func (d *PacketDevice) Read(p []byte) (int, error) {
	select {
	case <-d.done:
		return 0, io.ErrClosedPipe
	default:
	}
	select {
	case <-d.done:
		return 0, io.ErrClosedPipe
	case pkt := <-d.outbound:
		if len(pkt) > len(p) {
			return 0, io.ErrShortBuffer
		}
		return copy(p, pkt), nil
	}
}

func (d *PacketDevice) Write(p []byte) (int, error) {
	if len(p) > 65535 {
		return 0, errors.New("oversized IP packet")
	}
	select {
	case <-d.done:
		return 0, io.ErrClosedPipe
	default:
	}
	select {
	case <-d.done:
		return 0, io.ErrClosedPipe
	case d.inbound <- append([]byte(nil), p...):
	default: // Drop rather than block the shared IKE/ESP receive loop.
	}
	return len(p), nil
}

func (d *PacketDevice) Send(ctx context.Context, p []byte) error {
	if len(p) > 1280 {
		return errors.New("probe packet exceeds inner MTU")
	}
	select {
	case <-d.done:
		return io.ErrClosedPipe
	default:
	}
	select {
	case <-ctx.Done():
		return ctx.Err()
	case <-d.done:
		return io.ErrClosedPipe
	case d.outbound <- append([]byte(nil), p...):
		return nil
	}
}

func (d *PacketDevice) Receive(ctx context.Context) ([]byte, error) {
	select {
	case <-d.done:
		return nil, io.ErrClosedPipe
	default:
	}
	select {
	case <-ctx.Done():
		return nil, ctx.Err()
	case <-d.done:
		return nil, io.ErrClosedPipe
	case pkt := <-d.inbound:
		return pkt, nil
	}
}

func (d *PacketDevice) Close() error { d.once.Do(func() { close(d.done) }); return nil }
