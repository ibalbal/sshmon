//go:build darwin && !ios

package netd

import (
	"context"
	"errors"
	"net"
	"net/netip"
	"os/exec"
	"strings"
	"syscall"
	"time"
)

const (
	darwinIPBoundIF   = 25  // IP_BOUND_IF from <netinet/in.h>
	darwinIPv6BoundIF = 125 // IPV6_BOUND_IF from <netinet6/in6.h>
)

func supportsPhysicalInterfaceBind() bool {
	return true
}

func makeBindInterfaceControl(ifIndex int) func(network, address string, c syscall.RawConn) error {
	if ifIndex <= 0 {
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
			return err
		}
		// Never hard-fail dialing if the kernel rejects binding on a transient interface change.
		_ = sockErr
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
	rawConn, err := conn.SyscallConn()
	if err != nil {
		return
	}
	_ = rawConn.Control(func(fd uintptr) {
		if isV6 {
			_ = syscall.SetsockoptInt(int(fd), syscall.IPPROTO_IPV6, darwinIPv6BoundIF, ifIndex)
		} else {
			_ = syscall.SetsockoptInt(int(fd), syscall.IPPROTO_IP, darwinIPBoundIF, ifIndex)
		}
	})
}

// readRoutingSnapshot parses macOS `netstat -rn` tables without altering system routes.
func readRoutingSnapshot() routingSnapshot {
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
	ctx, cancel := context.WithTimeout(context.Background(), 400*time.Millisecond)
	defer cancel()
	out, err := exec.CommandContext(ctx, "/usr/sbin/scutil", "--dns").Output()
	if err != nil {
		return nil
	}
	return parseScutilRealDNSServers(string(out))
}

func invalidatePlatformTUNCache() {}

func isPlatformVirtualInterface(iface net.Interface) bool {
	return isVirtualInterfaceName(iface.Name)
}

func lookupPlatformBestRoute(_ netip.Addr) (routeEntry, bool) {
	return routeEntry{}, false
}

func isSocketBypassBlockedError(err error) bool {
	return errors.Is(err, syscall.EACCES) ||
		errors.Is(err, syscall.EPERM) ||
		errors.Is(err, syscall.ENETUNREACH) ||
		errors.Is(err, syscall.EHOSTUNREACH)
}
