package bypass

import (
	"net/netip"
	"strconv"
	"strings"
)

// Test-only parsers that turn captured `netstat -rn` tables into routing
// snapshots for decision-table tests. Production code reads routes via
// sysctl (darwin) / GetIpForwardTable2 (windows) and never runs netstat.

// fixtureNetstatDefaultIfaces extracts non-virtual interface names carrying `default` routes
// from `netstat -rn -f inet` / `-f inet6` output on macOS/BSD.
func fixtureNetstatDefaultIfaces(output string) []string {
	seen := make(map[string]bool)
	var out []string
	for _, line := range strings.Split(output, "\n") {
		fields := strings.Fields(line)
		if len(fields) < 4 {
			continue
		}
		if fields[0] != "default" {
			continue
		}
		// macOS netstat -rn columns: Destination Gateway Flags [Refs Use] Netif [Expire]
		// Netif is typically fields[3] (older/compact) or the token matching an interface name.
		// Specifically on macOS Sonoma/Sequoia:
		// default 192.168.1.1 UGScIg en0
		// default link#21 UCSg utun4
		var ifaceName string
		for idx := 3; idx < len(fields); idx++ {
			tok := fields[idx]
			if tok == "" {
				continue
			}
			// Skip purely numeric counters (Refs/Use/Expire)
			allDigits := true
			for i := 0; i < len(tok); i++ {
				if tok[i] < '0' || tok[i] > '9' {
					allDigits = false
					break
				}
			}
			if allDigits {
				continue
			}
			ifaceName = tok
			break
		}
		if ifaceName == "" || IsVirtualInterfaceName(ifaceName) {
			continue
		}
		if !seen[ifaceName] {
			seen[ifaceName] = true
			out = append(out, ifaceName)
		}
	}
	return out
}

// fixtureNetstatDestination converts a `netstat -rn` destination column into a prefix.
// netstat abbreviates IPv4 classfully: "10" = 10/8, "192.168.10" = /24, "128.0/1" = 128.0.0.0/1.
func fixtureNetstatDestination(dest string, v6 bool) (netip.Prefix, bool) {
	if dest == "default" {
		if v6 {
			return netip.PrefixFrom(netip.IPv6Unspecified(), 0), true
		}
		return netip.PrefixFrom(netip.IPv4Unspecified(), 0), true
	}
	addrPart, bitsPart, hasBits := strings.Cut(dest, "/")
	if pct := strings.Index(addrPart, "%"); pct >= 0 {
		addrPart = addrPart[:pct]
	}
	if v6 {
		addr, err := netip.ParseAddr(addrPart)
		if err != nil || !addr.Is6() {
			return netip.Prefix{}, false
		}
		bits := 128
		if hasBits {
			if bits, err = strconv.Atoi(bitsPart); err != nil || bits < 0 || bits > 128 {
				return netip.Prefix{}, false
			}
		}
		return netip.PrefixFrom(addr, bits).Masked(), true
	}
	octets := strings.Split(addrPart, ".")
	if len(octets) == 0 || len(octets) > 4 {
		return netip.Prefix{}, false
	}
	var raw [4]byte
	for i, o := range octets {
		v, err := strconv.Atoi(o)
		if err != nil || v < 0 || v > 255 {
			return netip.Prefix{}, false
		}
		raw[i] = byte(v)
	}
	bits := 8 * len(octets)
	if hasBits {
		var err error
		if bits, err = strconv.Atoi(bitsPart); err != nil || bits < 0 || bits > 32 {
			return netip.Prefix{}, false
		}
	}
	return netip.PrefixFrom(netip.AddrFrom4(raw), bits).Masked(), true
}

// fixtureNetstatRoutes extracts the unscoped, non-cloned routes from `netstat -rn -f inet[6]`.
// Interface-scoped (I) routes and per-host clones (W) are skipped so longest-prefix match over
// the result mirrors what the kernel picks for an ordinary unbound socket.
func fixtureNetstatRoutes(output string, v6 bool) []routeEntry {
	var out []routeEntry
	for _, line := range strings.Split(output, "\n") {
		fields := strings.Fields(line)
		if len(fields) < 4 || fields[0] == "Destination" {
			continue
		}
		flags := fields[2]
		if strings.ContainsAny(flags, "IWRB") {
			continue
		}
		var iface string
		for idx := 3; idx < len(fields); idx++ {
			if _, err := strconv.Atoi(fields[idx]); err == nil {
				continue
			}
			iface = fields[idx]
			break
		}
		if iface == "" {
			continue
		}
		pfx, ok := fixtureNetstatDestination(fields[0], v6)
		if !ok {
			continue
		}
		out = append(out, routeEntry{prefix: pfx, iface: iface, virtual: IsVirtualInterfaceName(iface)})
	}
	return out
}
