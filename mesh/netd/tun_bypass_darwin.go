//go:build darwin && !ios

package netd

import (
	"bufio"
	"context"
	"errors"
	"net"
	"net/netip"
	"os"
	"os/exec"
	"strings"
	"sync/atomic"
	"syscall"
	"time"
)

const (
	darwinIPBoundIF   = 25  // IP_BOUND_IF from <netinet/in.h>
	darwinIPv6BoundIF = 125 // IPV6_BOUND_IF from <netinet6/in6.h>
)

var (
	darwinBindRejected   atomic.Bool
	darwinSandboxCheckFn func() bool // optional unit-test override
)

func isMacAppSandbox() bool {
	if fn := darwinSandboxCheckFn; fn != nil {
		return fn()
	}
	if IsInProcessSandboxMode() {
		return true
	}
	return strings.TrimSpace(os.Getenv("APP_SANDBOX_CONTAINER_ID")) != ""
}

func supportsPhysicalInterfaceBind() bool {
	if darwinBindRejected.Load() || isMacAppSandbox() {
		return false
	}
	return true
}

func makeBindInterfaceControl(ifIndex int) func(network, address string, c syscall.RawConn) error {
	if ifIndex <= 0 || darwinBindRejected.Load() || isMacAppSandbox() {
		return nil
	}
	return func(network, _ string, c syscall.RawConn) error {
		var sockErr error
		if err := c.Control(func(fd uintptr) {
			if strings.HasSuffix(network, "6") {
				sockErr = syscall.SetsockoptInt(int(fd), syscall.IPPROTO_IPV6, darwinIPv6BoundIF, ifIndex)
			} else {
				sockErr = syscall.SetsockoptInt(int(fd), syscall.IPPROTO_IP, darwinIPBoundIF, ifIndex)
			}
		}); err != nil {
			if isSocketBypassBlockedError(err) {
				darwinBindRejected.Store(true)
			}
			// Never hard-fail dialing if App Sandbox or the kernel rejects raw socket control.
			return nil
		}
		if isSocketBypassBlockedError(sockErr) {
			darwinBindRejected.Store(true)
		}
		// Never hard-fail dialing if the kernel rejects binding on a transient interface change or sandbox restriction.
		return nil
	}
}

// setUDPConnBoundInterface binds an active UDP socket to ifIndex (>0) on macOS via IP_BOUND_IF / IPV6_BOUND_IF,
// or clears the binding (ifIndex == 0 -> IFSCOPE_NONE) to restore standard OS routing.
func setUDPConnBoundInterface(conn *net.UDPConn, isV6 bool, ifIndex int) {
	if conn == nil {
		return
	}
	if ifIndex < 0 {
		ifIndex = 0
	}
	if ifIndex > 0 && (darwinBindRejected.Load() || isMacAppSandbox()) {
		return
	}
	rawConn, err := conn.SyscallConn()
	if err != nil {
		return
	}
	var sockErr error
	_ = rawConn.Control(func(fd uintptr) {
		if isV6 {
			sockErr = syscall.SetsockoptInt(int(fd), syscall.IPPROTO_IPV6, darwinIPv6BoundIF, ifIndex)
		} else {
			sockErr = syscall.SetsockoptInt(int(fd), syscall.IPPROTO_IP, darwinIPBoundIF, ifIndex)
		}
	})
	if ifIndex > 0 && isSocketBypassBlockedError(sockErr) {
		darwinBindRejected.Store(true)
	}
}

// readRoutingSnapshot parses macOS `netstat -rn` tables without altering system routes.
// Inside App Sandbox, subprocess execution is skipped so dialing gracefully falls back to standard net.Dialer.
func readRoutingSnapshot() routingSnapshot {
	if isMacAppSandbox() {
		return routingSnapshot{}
	}
	v4Out, v6Out := readRoutingTables()
	return routingSnapshot{
		v4:    parseNetstatRoutes(v4Out, false),
		v6:    parseNetstatRoutes(v6Out, true),
		defV4: parseNetstatDefaultPhysicalInterfaces(v4Out),
		defV6: parseNetstatDefaultPhysicalInterfaces(v6Out),
	}
}

// readRoutingTables returns raw `netstat -rn` output for IPv4 and IPv6.
func readRoutingTables() (v4 string, v6 string) {
	if isMacAppSandbox() {
		return "", ""
	}
	ctx4, cancel4 := context.WithTimeout(context.Background(), 400*time.Millisecond)
	if out, err := exec.CommandContext(ctx4, "/usr/sbin/netstat", "-rn", "-f", "inet").Output(); err == nil {
		v4 = string(out)
	}
	cancel4()

	ctx6, cancel6 := context.WithTimeout(context.Background(), 400*time.Millisecond)
	if out, err := exec.CommandContext(ctx6, "/usr/sbin/netstat", "-rn", "-f", "inet6").Output(); err == nil {
		v6 = string(out)
	}
	cancel6()
	return v4, v6
}

func discoverLocalNonFakeDNSServers() []string {
	if isMacAppSandbox() {
		return parseResolvConfRealDNSServers("/etc/resolv.conf")
	}
	ctx, cancel := context.WithTimeout(context.Background(), 400*time.Millisecond)
	defer cancel()
	out, err := exec.CommandContext(ctx, "/usr/sbin/scutil", "--dns").Output()
	if err != nil {
		return parseResolvConfRealDNSServers("/etc/resolv.conf")
	}
	return parseScutilRealDNSServers(string(out))
}

func parseResolvConfRealDNSServers(path string) []string {
	f, err := os.Open(path)
	if err != nil {
		return nil
	}
	defer f.Close()

	seen := make(map[string]bool)
	var out []string
	sc := bufio.NewScanner(f)
	for sc.Scan() {
		line := strings.TrimSpace(sc.Text())
		if !strings.HasPrefix(line, "nameserver") {
			continue
		}
		fields := strings.Fields(line)
		if len(fields) < 2 {
			continue
		}
		rawIP := fields[1]
		if pct := strings.Index(rawIP, "%"); pct > 0 {
			rawIP = rawIP[:pct]
		}
		ip, err := netip.ParseAddr(rawIP)
		if err != nil {
			continue
		}
		ip = ip.Unmap()
		if ip.IsLoopback() || ip.IsUnspecified() || ip.IsLinkLocalUnicast() || isFakeIP(ip) {
			continue
		}
		hp := net.JoinHostPort(ip.String(), "53")
		if !seen[hp] {
			seen[hp] = true
			out = append(out, hp)
		}
	}
	return out
}

func invalidatePlatformTUNCache() {
	darwinBindRejected.Store(false)
}

func isPlatformVirtualInterface(iface net.Interface) bool {
	return isVirtualInterfaceName(iface.Name)
}

func lookupPlatformBestRoute(_ netip.Addr) (routeEntry, bool) {
	return routeEntry{}, false
}

func isSocketBypassBlockedError(err error) bool {
	return errors.Is(err, syscall.EACCES) || errors.Is(err, syscall.EPERM)
}
