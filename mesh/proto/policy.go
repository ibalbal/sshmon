package proto

import (
	"errors"
	"fmt"
	"net"
	"net/netip"
	"sort"
	"strconv"
	"strings"
)

const MaxLocalForwardPorts = 64

// NormalizeLocalForwardPorts validates, deduplicates, and sorts an explicit loopback port allowlist (1..65535).
func NormalizeLocalForwardPorts(ports []int) ([]int, error) {
	if len(ports) == 0 {
		return nil, nil
	}
	seen := make(map[int]struct{}, len(ports))
	out := make([]int, 0, len(ports))
	for _, p := range ports {
		if p <= 0 || p > 65535 {
			return nil, fmt.Errorf("localForwardPorts entry must be between 1 and 65535, got %d", p)
		}
		if _, dup := seen[p]; !dup {
			seen[p] = struct{}{}
			out = append(out, p)
		}
	}
	if len(out) > MaxLocalForwardPorts {
		return nil, fmt.Errorf("localForwardPorts cannot exceed %d ports", MaxLocalForwardPorts)
	}
	sort.Ints(out)
	return out, nil
}

// SanitizeLocalForwardPorts filters out invalid ports without failing, returning a sorted deduplicated slice.
func SanitizeLocalForwardPorts(ports []int) []int {
	if len(ports) == 0 {
		return nil
	}
	seen := make(map[int]struct{}, len(ports))
	out := make([]int, 0, len(ports))
	for _, p := range ports {
		if p <= 0 || p > 65535 {
			continue
		}
		if _, dup := seen[p]; !dup {
			seen[p] = struct{}{}
			out = append(out, p)
			if len(out) >= MaxLocalForwardPorts {
				break
			}
		}
	}
	if len(out) == 0 {
		return nil
	}
	sort.Ints(out)
	return out
}

// LocalForwardPolicyEscalates reports whether updating from (curAllow, curPorts) to (nextAllow, nextPorts)
// enables AllowLocalForwards, expands the allowed port set, or mutates ports while disabling (port-poisoning guard).
// Disabling AllowLocalForwards (true -> false) with empty nextPorts or a subset of curPorts is NOT an escalation
// (supports unsigned remote emergency kill-switch).
func LocalForwardPolicyEscalates(curAllow bool, curPorts []int, nextAllow bool, nextPorts []int) bool {
	normCur := SanitizeLocalForwardPorts(curPorts)
	normNext := SanitizeLocalForwardPorts(nextPorts)
	curSet := make(map[int]struct{}, len(normCur))
	for _, p := range normCur {
		curSet[p] = struct{}{}
	}
	if nextAllow && !curAllow {
		return true
	}
	for _, p := range normNext {
		if _, exists := curSet[p]; !exists {
			return true
		}
	}
	return false
}

// IntersectLocalForwardPorts computes the effective allowed loopback ports when a Share/Grant restricts access.
// When grantPorts is empty and grantAllow is true, all targetPorts remain permitted; otherwise only the intersection is allowed.
func IntersectLocalForwardPorts(targetAllow bool, targetPorts []int, grantAllow bool, grantPorts []int) (bool, []int) {
	if !targetAllow || !grantAllow {
		return false, nil
	}
	normTarget := SanitizeLocalForwardPorts(targetPorts)
	if len(normTarget) == 0 {
		return false, nil
	}
	normGrant := SanitizeLocalForwardPorts(grantPorts)
	if len(normGrant) == 0 {
		return true, normTarget
	}
	grantSet := make(map[int]struct{}, len(normGrant))
	for _, p := range normGrant {
		grantSet[p] = struct{}{}
	}
	var out []int
	for _, p := range normTarget {
		if _, ok := grantSet[p]; ok {
			out = append(out, p)
		}
	}
	if len(out) == 0 {
		return false, nil
	}
	return true, out
}

// CheckLocalForwardPortAllowed enforces fail-closed Dual-ACL for STREAM_LOCAL_PORT.
// Note: STREAM_LOCAL_PORT is strictly isolated from SUBNET_TCP (which blocks 127.0.0.1 via IsForbiddenTarget)
// and ONLY ever dials loopback 127.0.0.1 / ::1 on explicitly allowlisted ports signed in NodeSelfPolicy.
func CheckLocalForwardPortAllowed(selfPolicy NodeSelfPolicy, ticket *GrantTicketPayload, port int) error {
	if port <= 0 || port > 65535 {
		return fmt.Errorf("invalid local forward port %d", port)
	}
	if !selfPolicy.AllowLocalForwards {
		return errors.New("local port forwarding disabled by target node self-policy")
	}
	allowedPorts := SanitizeLocalForwardPorts(selfPolicy.LocalForwardPorts)
	if len(allowedPorts) == 0 {
		return errors.New("target node has no allowlisted local forward ports")
	}
	matchedSelf := false
	for _, p := range allowedPorts {
		if p == port {
			matchedSelf = true
			break
		}
	}
	if !matchedSelf {
		return fmt.Errorf("port %d is not in target node's localForwardPorts allowlist", port)
	}
	if ticket != nil {
		if !ticket.AllowLocalForwards {
			return errors.New("grantTicket does not allow local port forwarding")
		}
		grantPorts := SanitizeLocalForwardPorts(ticket.LocalForwardPorts)
		if len(grantPorts) > 0 {
			matchedGrant := false
			for _, gp := range grantPorts {
				if gp == port {
					matchedGrant = true
					break
				}
			}
			if !matchedGrant {
				return fmt.Errorf("port %d is not permitted by grantTicket localForwardPorts", port)
			}
		}
	}
	return nil
}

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
