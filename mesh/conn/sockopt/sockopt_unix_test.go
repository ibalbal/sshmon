//go:build darwin || linux

package sockopt

import (
	"errors"
	"net"
	"runtime"
	"strings"
	"syscall"
	"testing"
)

func TestInteractiveTCPControlAppliesKernelQoS(t *testing.T) {
	fd, err := syscall.Socket(syscall.AF_INET, syscall.SOCK_STREAM, 0)
	if err != nil {
		if strings.Contains(err.Error(), "operation not permitted") || errors.Is(err, syscall.EPERM) {
			t.Skipf("socket creation restricted in sandbox: %v", err)
		}
		t.Fatalf("syscall.Socket: %v", err)
	}
	defer syscall.Close(fd)

	raw := &stubRawConn{fd: uintptr(fd)}
	if err := InteractiveTCPControl("tcp4", "127.0.0.1:22", raw); err != nil {
		t.Fatalf("InteractiveTCPControl: %v", err)
	}

	tos, err := syscall.GetsockoptInt(fd, syscall.IPPROTO_IP, syscall.IP_TOS)
	if err != nil {
		t.Fatalf("GetsockoptInt(IP_TOS): %v", err)
	}
	if tos&0x10 == 0 {
		t.Fatalf("expected IP_TOS LOWDELAY (0x10), got 0x%x", tos)
	}
	if runtime.GOOS == "darwin" {
		svc, err := syscall.GetsockoptInt(fd, syscall.SOL_SOCKET, 0x1116)
		if err != nil {
			t.Fatalf("GetsockoptInt(SO_NET_SERVICE_TYPE): %v", err)
		}
		if svc != 3 {
			t.Fatalf("expected Darwin SO_NET_SERVICE_TYPE=3 (NET_SERVICE_TYPE_VI), got %d", svc)
		}
	}
}

type stubRawConn struct {
	fd uintptr
}

func (s *stubRawConn) Control(f func(fd uintptr)) error { f(s.fd); return nil }
func (s *stubRawConn) Read(_ func(fd uintptr) bool) error {
	return nil
}
func (s *stubRawConn) Write(_ func(fd uintptr) bool) error {
	return nil
}

func TestApplyInteractiveTCPSafeOnNilAndNonTCP(t *testing.T) {
	ApplyInteractiveTCP(nil)
	p1, p2 := net.Pipe()
	defer p1.Close()
	defer p2.Close()
	ApplyInteractiveTCP(p1)
	ApplyInteractiveUDP(nil)
	if err := InteractiveTCPControl("tcp4", "127.0.0.1:22", nil); err != nil {
		t.Fatalf("InteractiveTCPControl(nil) returned error: %v", err)
	}
}
