//go:build darwin || linux

package sockopt

import (
	"context"
	"errors"
	"net"
	"runtime"
	"syscall"
	"testing"
	"time"

	"golang.org/x/sys/unix"
)

func TestSSHTransportTCPOptionsOnLoopback(t *testing.T) {
	for _, mode := range []string{"Control", "Apply"} {
		t.Run(mode, func(t *testing.T) {
			listener, err := net.ListenTCP("tcp4", &net.TCPAddr{IP: net.IPv4(127, 0, 0, 1)})
			if errors.Is(err, syscall.EPERM) || errors.Is(err, syscall.EACCES) {
				t.Skipf("loopback listener restricted: %v", err)
			}
			if err != nil {
				t.Fatal(err)
			}
			defer listener.Close()

			dialer := net.Dialer{Timeout: 2 * time.Second}
			if mode == "Control" {
				dialer.Control = SSHTransportTCPControl
			}
			conn, err := dialer.DialContext(context.Background(), "tcp4", listener.Addr().String())
			if err != nil {
				t.Fatal(err)
			}
			defer conn.Close()
			tcpConn := conn.(*net.TCPConn)
			if mode == "Apply" {
				if err := tcpConn.SetNoDelay(false); err != nil {
					t.Fatal(err)
				}
				ApplySSHTransportTCP(tcpConn)
			}
			raw, err := tcpConn.SyscallConn()
			if err != nil {
				t.Fatal(err)
			}
			check := func(fd uintptr, name string, level, option, want int) {
				t.Helper()
				value, err := unix.GetsockoptInt(int(fd), level, option)
				if err != nil || value != want {
					t.Errorf("%s = %d, error = %v, want %d", name, value, err, want)
				}
			}
			if err := raw.Control(func(fd uintptr) {
				// Darwin returns its internal flag value for an enabled TCP_NODELAY.
				noDelay, err := unix.GetsockoptInt(int(fd), unix.IPPROTO_TCP, unix.TCP_NODELAY)
				if err != nil || noDelay == 0 {
					t.Errorf("TCP_NODELAY = %d, error = %v, want enabled", noDelay, err)
				}
				check(fd, "TCP_NOTSENT_LOWAT", unix.IPPROTO_TCP, unix.TCP_NOTSENT_LOWAT, 16*1024)
				check(fd, "IP_TOS", unix.IPPROTO_IP, unix.IP_TOS, 0)
				if runtime.GOOS == "darwin" {
					check(fd, "SO_NET_SERVICE_TYPE", unix.SOL_SOCKET, 0x1116, 8)
				}
			}); err != nil {
				t.Fatal(err)
			}
		})
	}
}

func TestApplySSHTransportTCPSafeOnNilAndNonTCP(t *testing.T) {
	ApplySSHTransportTCP(nil)
	p1, p2 := net.Pipe()
	defer p1.Close()
	defer p2.Close()
	ApplySSHTransportTCP(p1)
	ApplyInteractiveUDP(nil)
	if err := SSHTransportTCPControl("tcp4", "127.0.0.1:22", nil); err != nil {
		t.Fatalf("SSHTransportTCPControl(nil): %v", err)
	}
}
