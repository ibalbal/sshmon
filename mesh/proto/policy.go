package proto

import (
	"errors"
	"net"
	"net/netip"
	"strconv"
	"strings"
)

// IsForbiddenTarget strictly blocks loopback, unspecified, multicast, and cloud/link-local metadata IPs
// so a subnet connector can NEVER be tricked into exposing local 127.0.0.1 services via SUBNET_TCP.
func IsForbiddenTarget(addr netip.Addr) bool {
	if !addr.IsValid() {
		return true
	}
	addr = addr.Unmap()
	if addr.IsLoopback() || addr.IsUnspecified() || addr.IsMulticast() || addr.IsLinkLocalUnicast() || addr.IsLinkLocalMulticast() {
		return true
	}
	return false
}

// ValidateAndCheckTarget checks whether hostPort (resolved IP:port) is permitted by policy and lanSubnets.
func (p SubnetPolicy) AllowsAddrPort(ip netip.Addr, port uint16, lanSubnets []string) error {
	if port == 0 {
		return errors.New("invalid port 0")
	}
	ip = ip.Unmap()
	if IsForbiddenTarget(ip) {
		return errors.New("target address is loopback or link-local forbidden")
	}
	switch p.Mode {
	case SubnetNone, "":
		return errors.New("subnet access is disabled on this node")
	case SubnetLANAuto:
		for _, cidr := range lanSubnets {
			prefix, err := netip.ParsePrefix(strings.TrimSpace(cidr))
			if err == nil && prefix.Masked().Contains(ip) {
				return nil
			}
		}
		return errors.New("target IP is outside node's local LAN subnets")
	case SubnetCustomList:
		for _, rule := range p.AllowedRules {
			if matchCustomRule(strings.TrimSpace(rule), ip, port) {
				return nil
			}
		}
		return errors.New("target is not in allowed subnet/IP whitelist")
	default:
		return errors.New("unknown subnet mode")
	}
}

// matchCustomRule matches rules like:
//   - "192.168.1.50" (any port)
//   - "192.168.1.50:22" (exact port)
//   - "192.168.1.0/24" (any port in CIDR)
//   - "192.168.1.0/24:22" or "192.168.1.0/24:22,80,443"
func matchCustomRule(rule string, ip netip.Addr, port uint16) bool {
	if rule == "" {
		return false
	}
	hostPart := rule
	portPart := ""

	// Check if there is a port suffix after CIDR or IPv4 or [IPv6]
	if strings.Contains(rule, "/") {
		slashIdx := strings.Index(rule, "/")
		rest := rule[slashIdx+1:]
		if colonIdx := strings.Index(rest, ":"); colonIdx >= 0 {
			hostPart = rule[:slashIdx+1+colonIdx]
			portPart = rest[colonIdx+1:]
		}
	} else if h, p, err := net.SplitHostPort(rule); err == nil {
		hostPart = h
		portPart = p
	}

	if portPart != "" && portPart != "*" {
		matchedPort := false
		for _, tok := range strings.Split(portPart, ",") {
			tok = strings.TrimSpace(tok)
			if strings.Contains(tok, "-") {
				bounds := strings.SplitN(tok, "-", 2)
				lo, err1 := strconv.Atoi(bounds[0])
				hi, err2 := strconv.Atoi(bounds[1])
				if err1 == nil && err2 == nil && int(port) >= lo && int(port) <= hi {
					matchedPort = true
					break
				}
			} else if v, err := strconv.Atoi(tok); err == nil && uint16(v) == port {
				matchedPort = true
				break
			}
		}
		if !matchedPort {
			return false
		}
	}

	if strings.Contains(hostPart, "/") {
		prefix, err := netip.ParsePrefix(hostPart)
		if err != nil {
			return false
		}
		return prefix.Masked().Contains(ip)
	}
	ruleIP, err := netip.ParseAddr(strings.Trim(hostPart, "[]"))
	if err != nil {
		return false
	}
	return ruleIP.Unmap() == ip
}
