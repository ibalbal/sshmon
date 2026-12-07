// Package connectors provides pure-stdlib signature verification, read-only
// inbound webhook parsing, redacted outbound payload formatting, and SSRF
// validation for Slack and Linear connectors.
//
// SECURITY INVARIANT (N8): External chat/issue connectors are strictly read-only
// triage & notification channels and can NEVER bypass Ed25519 human approvals.
package connectors

import (
	"context"
	"errors"
	"fmt"
	"net"
	"net/netip"
	"net/url"
	"strconv"
	"strings"
	"unicode/utf8"
)

const maxWebhookURLBytes = 2048

var (
	ErrInvalidWebhookURL = errors.New("invalid outbound webhook URL")
	ErrSSRFBlocked       = errors.New("outbound webhook URL targets blocked address")

	blockedIPPrefixes = []netip.Prefix{
		netip.MustParsePrefix("0.0.0.0/8"),       // RFC 1122 "this network"
		netip.MustParsePrefix("10.0.0.0/8"),      // RFC 1918 private
		netip.MustParsePrefix("100.64.0.0/10"),   // RFC 6598 CGNAT
		netip.MustParsePrefix("127.0.0.0/8"),     // loopback
		netip.MustParsePrefix("169.254.0.0/16"),  // link-local / cloud metadata
		netip.MustParsePrefix("172.16.0.0/12"),   // RFC 1918 private
		netip.MustParsePrefix("192.0.0.0/24"),    // IETF protocol assignments
		netip.MustParsePrefix("192.0.2.0/24"),    // TEST-NET-1
		netip.MustParsePrefix("192.168.0.0/16"),  // RFC 1918 private
		netip.MustParsePrefix("198.18.0.0/15"),   // benchmark
		netip.MustParsePrefix("198.51.100.0/24"), // TEST-NET-2
		netip.MustParsePrefix("203.0.113.0/24"),  // TEST-NET-3
		netip.MustParsePrefix("224.0.0.0/4"),     // multicast
		netip.MustParsePrefix("240.0.0.0/4"),     // reserved / broadcast
		netip.MustParsePrefix("::/128"),          // unspecified
		netip.MustParsePrefix("::1/128"),         // loopback
		netip.MustParsePrefix("64:ff9b::/96"),    // NAT64 well-known
		netip.MustParsePrefix("100::/64"),        // discard-only
		netip.MustParsePrefix("2001:db8::/32"),   // documentation
		netip.MustParsePrefix("fc00::/7"),        // IPv6 ULA
		netip.MustParsePrefix("fe80::/10"),       // IPv6 link-local
		netip.MustParsePrefix("ff00::/8"),        // IPv6 multicast
	}
)

// IsBlockedIP reports whether addr is loopback, RFC1918, link-local, CGNAT,
// unspecified, multicast, IPv6 ULA, documentation/reserved, or carries a zone ID.
func IsBlockedIP(addr netip.Addr) bool {
	if !addr.IsValid() || addr.Zone() != "" {
		return true
	}
	unmapped := addr.Unmap()
	if unmapped.IsLoopback() ||
		unmapped.IsPrivate() ||
		unmapped.IsLinkLocalUnicast() ||
		unmapped.IsLinkLocalMulticast() ||
		unmapped.IsMulticast() ||
		unmapped.IsUnspecified() ||
		unmapped.IsInterfaceLocalMulticast() {
		return true
	}
	for _, pref := range blockedIPPrefixes {
		if pref.Contains(unmapped) {
			return true
		}
	}
	return false
}

// ValidateOutboundWebhookURL validates that raw is an `https://` URL without
// embedded credentials, control characters, localhost/internal hostnames, or
// loopback/RFC1918/link-local/CGNAT/unspecified/IPv6-ULA IP literals.
func ValidateOutboundWebhookURL(raw string) (*url.URL, error) {
	if raw == "" || strings.TrimSpace(raw) == "" {
		return nil, fmt.Errorf("%w: URL is required", ErrInvalidWebhookURL)
	}
	if len(raw) > maxWebhookURLBytes {
		return nil, fmt.Errorf("%w: URL exceeds %d bytes", ErrInvalidWebhookURL, maxWebhookURLBytes)
	}
	if !utf8.ValidString(raw) || hasControlChars(raw) {
		return nil, fmt.Errorf("%w: URL contains control characters or invalid UTF-8", ErrInvalidWebhookURL)
	}
	trimmed := strings.TrimSpace(raw)
	u, err := url.Parse(trimmed)
	if err != nil {
		return nil, fmt.Errorf("%w: %v", ErrInvalidWebhookURL, err)
	}
	if !strings.EqualFold(u.Scheme, "https") {
		return nil, fmt.Errorf("%w: scheme must be https", ErrInvalidWebhookURL)
	}
	if u.User != nil {
		return nil, fmt.Errorf("%w: embedded credentials are forbidden", ErrInvalidWebhookURL)
	}
	host := strings.TrimSpace(u.Hostname())
	if host == "" {
		return nil, fmt.Errorf("%w: host is required", ErrInvalidWebhookURL)
	}
	if portStr := u.Port(); portStr != "" {
		port, perr := strconv.Atoi(portStr)
		if perr != nil || port < 1 || port > 65535 {
			return nil, fmt.Errorf("%w: invalid port %q", ErrInvalidWebhookURL, portStr)
		}
	}

	// Handle IP literal (including IPv6 zone suffixes rejected inside IsBlockedIP).
	if addr, perr := netip.ParseAddr(host); perr == nil {
		if IsBlockedIP(addr) {
			return nil, fmt.Errorf("%w: IP %s is not permitted", ErrSSRFBlocked, addr.String())
		}
		return u, nil
	}
	if strings.Contains(host, "%") {
		return nil, fmt.Errorf("%w: zone-scoped host literal is forbidden", ErrSSRFBlocked)
	}

	normHost := strings.TrimSuffix(strings.ToLower(host), ".")
	if normHost == "" ||
		normHost == "localhost" ||
		strings.HasSuffix(normHost, ".localhost") ||
		strings.HasSuffix(normHost, ".local") ||
		strings.HasSuffix(normHost, ".internal") ||
		normHost == "metadata.google.internal" {
		return nil, fmt.Errorf("%w: hostname %q is not permitted", ErrSSRFBlocked, normHost)
	}
	if !strings.Contains(normHost, ".") {
		return nil, fmt.Errorf("%w: single-label hostname %q is not permitted", ErrSSRFBlocked, normHost)
	}
	// Reject non-canonical numeric/octal/hex IPv4 forms (e.g. 127.1, 0177.0.0.1, 0x7f.0.0.1).
	if lastDot := strings.LastIndexByte(normHost, '.'); lastDot >= 0 {
		tld := normHost[lastDot+1:]
		if !hasASCIILetter(tld) {
			return nil, fmt.Errorf("%w: numeric-TLD hostname %q is not permitted", ErrSSRFBlocked, normHost)
		}
	}
	return u, nil
}

func hasASCIILetter(s string) bool {
	for i := 0; i < len(s); i++ {
		if (s[i] >= 'a' && s[i] <= 'z') || (s[i] >= 'A' && s[i] <= 'Z') {
			return true
		}
	}
	return false
}

// NewSafeWebhookDialContext wraps dialer to defend against DNS-rebinding SSRF by
// resolving hostnames via net.DefaultResolver and validating every IP with IsBlockedIP
// before dialing the verified IP literal directly.
func NewSafeWebhookDialContext(dialer *net.Dialer) func(ctx context.Context, network, address string) (net.Conn, error) {
	if dialer == nil {
		dialer = &net.Dialer{}
	}
	return func(ctx context.Context, network, address string) (net.Conn, error) {
		host, port, err := net.SplitHostPort(address)
		if err != nil {
			return nil, fmt.Errorf("%w: %v", ErrInvalidWebhookURL, err)
		}
		if addr, perr := netip.ParseAddr(strings.Trim(host, "[]")); perr == nil {
			if IsBlockedIP(addr) {
				return nil, fmt.Errorf("%w: %s", ErrSSRFBlocked, addr.String())
			}
			return dialer.DialContext(ctx, network, net.JoinHostPort(addr.Unmap().String(), port))
		}
		addrs, err := net.DefaultResolver.LookupNetIP(ctx, "ip", host)
		if err != nil {
			return nil, err
		}
		if len(addrs) == 0 {
			return nil, fmt.Errorf("%w: host resolved to no addresses", ErrSSRFBlocked)
		}
		for _, a := range addrs {
			if IsBlockedIP(a) {
				return nil, fmt.Errorf("%w: resolved IP %s is blocked", ErrSSRFBlocked, a.String())
			}
		}
		return dialer.DialContext(ctx, network, net.JoinHostPort(addrs[0].Unmap().String(), port))
	}
}

func hasControlChars(s string) bool {
	for _, r := range s {
		if r < 0x20 || r == 0x7f {
			return true
		}
	}
	return false
}
