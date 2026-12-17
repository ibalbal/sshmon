//go:build unix && !ios

package conn

import (
	"bufio"
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"syscall"
	"testing"
	"time"

	"golang.org/x/crypto/ssh"

	"sshmon/mesh/proto"
	"sshmon/mesh/sshcore"
)

func TestPlannerOpenSSHProxyDirectivePrecedence(t *testing.T) {
	binary, err := exec.LookPath("ssh")
	if err != nil {
		t.Skip("system OpenSSH is unavailable")
	}
	for _, tc := range []struct{ name, directives, wantCommand, wantJump string }{
		{"command first", "ProxyCommand nc %h %p\n ProxyJump jump", "nc 127.0.0.1 22", ""},
		{"jump first", "ProxyJump jump\n ProxyCommand nc %h %p", "", "jump"},
		{"command none", "ProxyCommand none\n ProxyJump jump", "", ""},
		{"jump none", "ProxyJump none\n ProxyCommand nc %h %p", "nc 127.0.0.1 22", ""},
	} {
		t.Run(tc.name, func(t *testing.T) {
			config := filepath.Join(t.TempDir(), "ssh_config")
			source := "Host destination\n HostName 127.0.0.1\n User guest\n " + tc.directives +
				"\nHost jump\n HostName 192.0.2.2\n User proxyuser\n Port 2201\n"
			if err := os.WriteFile(config, []byte(source), 0600); err != nil {
				t.Fatal(err)
			}
			resolver := NewOpenSSHConfigResolver(WithSSHBinary(binary))
			resolver.run = func(ctx context.Context, binary string, args []string) (string, error) {
				return resolver.execSSH(ctx, binary, append([]string{"-F", config}, args...))
			}
			planner := NewPlanner(PlannerConfig{Caps: PlatformCaps{OpenSSH: true}, SSHConfig: resolver})
			plan, err := planner.Plan(context.Background(), ConnectionTarget{SSHConfigAlias: "destination"})
			if err != nil || plan.Target.DialCommand != tc.wantCommand ||
				strings.Join(plan.OpenSSHJumpAliases(), ",") != tc.wantJump {
				t.Fatalf("OpenSSH precedence mismatch: plan=%+v error=%v", plan, err)
			}
			if tc.wantJump != "" {
				hop := plan.Target.JumpChain[0]
				if plan.Candidates[0].Engine != proto.EngineOpenSSH || plan.Candidates[0].Kind != proto.RouteJump ||
					hop.Host != "192.0.2.2" || hop.Username != "proxyuser" || hop.Port != 2201 {
					t.Fatalf("unresolved OpenSSH jump: %+v, %+v", plan.Candidates[0], hop)
				}
			}
		})
	}
}

func TestProxyCommandPipeLifecycle(t *testing.T) {
	const script = "/bin/sh -c 'sleep 60 & printf \"%s %s\\n\" \"$$\" \"$!\"; wait'"
	c, err := dialProxyCommand(context.Background(), script, "unused:22")
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()
	_ = c.SetReadDeadline(time.Now().Add(time.Second))
	rd := bufio.NewReader(c)
	var leader, child int
	if _, err := fmt.Fscanln(rd, &leader, &child); err != nil {
		t.Fatalf("read process IDs: %v", err)
	}
	if err := c.SetDeadline(time.Now().Add(20 * time.Millisecond)); err != nil {
		t.Fatal(err)
	}
	if _, err := rd.ReadByte(); !errors.Is(err, os.ErrDeadlineExceeded) {
		t.Fatalf("read deadline: %v", err)
	}
	if err := c.Close(); err != nil {
		t.Fatal(err)
	}
	deadline := time.Now().Add(time.Second)
	for _, pid := range []int{leader, child} {
		for syscall.Kill(pid, 0) == nil && time.Now().Before(deadline) {
			time.Sleep(10 * time.Millisecond)
		}
		if err := syscall.Kill(pid, 0); !errors.Is(err, syscall.ESRCH) {
			t.Errorf("ProxyCommand process %d remains: kill(0): %v", pid, err)
		}
	}
}

func TestProxyCommandStderrSanitizedBounded(t *testing.T) {
	script := `/bin/sh -c 'printf "password=supersecret "; /usr/bin/yes filler | /usr/bin/head -c 20000' >&2`
	c, err := dialProxyCommand(context.Background(), script, "unused:22")
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()
	_ = c.SetReadDeadline(time.Now().Add(time.Second))
	_, err = c.Read(make([]byte, 1))
	if !errors.Is(err, io.EOF) {
		t.Fatalf("expected stderr-decorated EOF, got %v", err)
	}
	message := err.Error()
	if !strings.Contains(message, "password=[REDACTED]") || strings.Contains(message, "supersecret") || len(message) > proxyStderrLimit+64 {
		t.Fatalf("unsafe diagnostic: size=%d, prefix=%q", len(message), message[:min(len(message), 64)])
	}
}

func TestDialOpenSSHProxyHalfClose(t *testing.T) {
	planner := NewPlanner(PlannerConfig{
		Caps: PlatformCaps{OpenSSH: true, BypassTUN: true},
		SSHConfig: &stubSSHConfigResolver{result: SSHConfigResult{
			Hostname: "10.5.5.5", ProxyCommand: "cat", GSSAPIAuthentication: true,
		}},
		Preferences: func() Preferences { return Preferences{BypassTUN: true} },
	})
	plan, err := planner.Plan(context.Background(), ConnectionTarget{SSHConfigAlias: "proxy-test", Username: "guest"})
	if err != nil {
		t.Fatal(err)
	}
	c, route, err := NewNetDialer(NetDialerConfig{}).DialOpenSSH(context.Background(), plan)
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()
	if route.Engine != proto.EngineOpenSSH || route.Kind != proto.RouteDirect || route.RTTms != -1 ||
		route.BypassTUN || route.Interface != "" || len(route.Via) != 0 {
		t.Fatalf("unexpected proxy route: %+v", route)
	}
	_ = c.SetDeadline(time.Now().Add(time.Second))
	if _, err := io.WriteString(c, "proxy-stream"); err != nil {
		t.Fatal(err)
	}
	if err := c.(interface{ CloseWrite() error }).CloseWrite(); err != nil {
		t.Fatal(err)
	}
	out, err := io.ReadAll(c)
	if err != nil || string(out) != "proxy-stream" {
		t.Fatalf("half-close output = %q, %v", out, err)
	}
}

func TestProxyCommandSSHCoreHandshake(t *testing.T) {
	nc, err := exec.LookPath("nc")
	if err != nil {
		t.Skip("nc is unavailable")
	}
	ln := testProxySSHServer(t)
	addr := ln.Addr().(*net.TCPAddr)
	planner := NewPlanner(PlannerConfig{
		Caps: PlatformCaps{OpenSSH: true},
		SSHConfig: &stubSSHConfigResolver{result: SSHConfigResult{
			Hostname: addr.IP.String(), Port: addr.Port, ProxyCommand: nc + " %h %p",
		}},
	})
	plan, err := planner.Plan(context.Background(), ConnectionTarget{SSHConfigAlias: "use-proxy", Username: "alice"})
	if err != nil {
		t.Fatal(err)
	}
	dialer := NewNetDialer(NetDialerConfig{})
	pool := sshcore.NewPool()
	defer pool.Close()
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	client, err := pool.Authenticate(ctx, BuildReconnectRequest(plan, plan.Candidates[0]), sshcore.DialOptions{
		Transport:       dialer.Transport(),
		HostKeyCallback: func(context.Context, sshcore.HostKeyCheckInfo) error { return nil },
	})
	if err != nil {
		t.Fatal(err)
	}
	defer client.Release()
	if client.HandshakeRTTms() < 0 {
		t.Errorf("SSH handshake did not measure route RTT: %d", client.HandshakeRTTms())
	}
}

func testProxySSHServer(t *testing.T) net.Listener {
	t.Helper()
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = ln.Close() })
	_, key, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	signer, err := ssh.NewSignerFromKey(key)
	if err != nil {
		t.Fatal(err)
	}
	cfg := &ssh.ServerConfig{NoClientAuth: true}
	cfg.AddHostKey(signer)
	done := make(chan struct{})
	go func() {
		defer close(done)
		c, err := ln.Accept()
		if err != nil {
			return
		}
		defer c.Close()
		server, channels, requests, err := ssh.NewServerConn(c, cfg)
		if err != nil {
			return
		}
		defer server.Close()
		go ssh.DiscardRequests(requests)
		for ch := range channels {
			_ = ch.Reject(ssh.Prohibited, "no channels")
		}
	}()
	t.Cleanup(func() { _ = ln.Close(); <-done })
	return ln
}
