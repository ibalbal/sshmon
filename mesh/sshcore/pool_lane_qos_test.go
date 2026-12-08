//go:build darwin || linux

package sshcore

import (
	"context"
	"errors"
	"net"
	"runtime"
	"strings"
	"syscall"
	"testing"
	"time"
)

func TestInteractiveTCPSocketOptionsLaneScoped(t *testing.T) {
	ln, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		if strings.Contains(err.Error(), "operation not permitted") || errors.Is(err, syscall.EPERM) {
			t.Skipf("loopback TCP listen restricted in sandbox: %v", err)
		}
		t.Fatalf("net.Listen: %v", err)
	}
	defer ln.Close()
	go func() {
		for {
			c, aerr := ln.Accept()
			if aerr != nil {
				return
			}
			go func(conn net.Conn) {
				defer conn.Close()
				var b [1]byte
				_, _ = conn.Read(b[:])
			}(c)
		}
	}()

	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()

	intConn, err := dialTransport(ctx, ln.Addr().String(), 2*time.Second, TransportHint{Lane: PoolLaneInteractive}, DialOptions{})
	if err != nil {
		if strings.Contains(err.Error(), "operation not permitted") || errors.Is(err, syscall.EPERM) {
			t.Skipf("loopback TCP dial restricted in sandbox: %v", err)
		}
		t.Fatalf("dial interactive: %v", err)
	}
	defer intConn.Close()

	bulkConn, err := dialTransport(ctx, ln.Addr().String(), 2*time.Second, TransportHint{Lane: PoolLaneBulk}, DialOptions{})
	if err != nil {
		t.Fatalf("dial bulk: %v", err)
	}
	defer bulkConn.Close()

	checkOpts := func(c net.Conn) (tos int, svc int) {
		tc := c.(*net.TCPConn)
		raw, rerr := tc.SyscallConn()
		if rerr != nil {
			t.Fatalf("SyscallConn: %v", rerr)
		}
		_ = raw.Control(func(fd uintptr) {
			tos, _ = syscall.GetsockoptInt(int(fd), syscall.IPPROTO_IP, syscall.IP_TOS)
			if runtime.GOOS == "darwin" {
				svc, _ = syscall.GetsockoptInt(int(fd), syscall.SOL_SOCKET, 0x1116)
			}
		})
		return tos, svc
	}

	intTOS, intSvc := checkOpts(intConn)
	if intTOS&0x10 == 0 {
		t.Fatalf("expected interactive TCP IP_TOS LOWDELAY (0x10), got 0x%x", intTOS)
	}
	if runtime.GOOS == "darwin" && intSvc != 3 {
		t.Fatalf("expected Darwin interactive SO_NET_SERVICE_TYPE=3 (VI), got %d", intSvc)
	}

	bulkTOS, bulkSvc := checkOpts(bulkConn)
	if bulkTOS != 0 {
		t.Fatalf("expected bulk TCP IP_TOS default 0, got 0x%x", bulkTOS)
	}
	if runtime.GOOS == "darwin" && bulkSvc == 3 {
		t.Fatalf("expected Darwin bulk TCP not to set SO_NET_SERVICE_TYPE=VI, got %d", bulkSvc)
	}
}
