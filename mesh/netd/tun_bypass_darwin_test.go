//go:build darwin && !ios

package netd

import (
	"context"
	"io"
	"net"
	"testing"
	"time"
)

func TestDarwinSandboxDialDirectBypassTUNFallback(t *testing.T) {
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("listen loopback: %v", err)
	}
	defer ln.Close()

	go func() {
		conn, aerr := ln.Accept()
		if aerr != nil {
			return
		}
		defer conn.Close()
		_, _ = io.Copy(conn, conn)
	}()

	prevFn := darwinSandboxCheckFn
	prevInProc := IsInProcessSandboxMode()
	darwinSandboxCheckFn = func() bool { return true }
	SetInProcessSandboxMode(true)
	InvalidateTUNBypassCache()
	defer func() {
		darwinSandboxCheckFn = prevFn
		SetInProcessSandboxMode(prevInProc)
		InvalidateTUNBypassCache()
	}()

	if supportsPhysicalInterfaceBind() {
		t.Fatal("expected supportsPhysicalInterfaceBind() == false under macOS App Sandbox")
	}
	if snap := readRoutingSnapshot(); len(snap.v4) != 0 || len(snap.v6) != 0 || len(snap.defV4) != 0 {
		t.Fatalf("expected empty routing snapshot without spawning netstat in sandbox, got %+v", snap)
	}
	if ctrl := makeBindInterfaceControl(6); ctrl != nil {
		t.Fatal("expected nil bind control under macOS App Sandbox")
	}

	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	conn, err := DialDirectBypassTUN(ctx, ln.Addr().String())
	if err != nil {
		t.Fatalf("DialDirectBypassTUN sandbox fallback failed: %v", err)
	}
	defer conn.Close()

	want := "sandbox-direct-ok"
	if _, err := conn.Write([]byte(want)); err != nil {
		t.Fatalf("write: %v", err)
	}
	buf := make([]byte, len(want))
	if _, err := io.ReadFull(conn, buf); err != nil {
		t.Fatalf("read: %v", err)
	}
	if string(buf) != want {
		t.Fatalf("echo mismatch: got %q want %q", string(buf), want)
	}
}
