package netd

import (
	"context"
	"crypto/tls"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/netip"
	"net/url"
	"strconv"
	"strings"
	"sync/atomic"
	"time"
)

const (
	soapEnvelopeNS                 = "http://schemas.xmlsoap.org/soap/envelope/"
	upnpControlNS                  = "urn:schemas-upnp-org:control-1-0"
	maxUPnPDescBytes               = 256 * 1024
	maxUPnPSOAPResponseBytes       = 64 * 1024
	defaultUPnPTLSHandshakeTimeout = 1200 * time.Millisecond
)

var (
	errUPnPRedirectForbidden = errors.New("upnp http redirects are forbidden")
	errUPnPDialBlocked       = errors.New("blocked upnp dial to disallowed host")
)

// preSendDialError marks errors returned before any HTTP request bytes were written
// (TCP connect, TLS handshake, or pre-write gate), proving zero SOAP bytes reached the router.
type preSendDialError struct {
	err error
}

func (e preSendDialError) Error() string { return e.err.Error() }
func (e preSendDialError) Unwrap() error { return e.err }

// preSendGateConn checks dialCtx before the very first application-layer Write so a seal/cancel
// arriving after TCP connect / TLS handshake completes still aborts before sending HTTP headers.
type preSendGateConn struct {
	net.Conn
	dialCtx context.Context
	sent    atomic.Bool
}

func (c *preSendGateConn) Write(b []byte) (int, error) {
	if !c.sent.Load() {
		if err := c.dialCtx.Err(); err != nil {
			return 0, preSendDialError{err: err}
		}
		c.sent.Store(true)
	}
	return c.Conn.Write(b)
}

type (
	upnpLocalIPCtxKey struct{}
	upnpDialCtxKey    struct{}
)

func withUPnPLocalIP(ctx context.Context, localIP netip.Addr) context.Context {
	return context.WithValue(ctx, upnpLocalIPCtxKey{}, localIP.Unmap())
}

func upnpLocalIPFromContext(ctx context.Context) (netip.Addr, bool) {
	ip, ok := ctx.Value(upnpLocalIPCtxKey{}).(netip.Addr)
	return ip, ok && ip.IsValid() && ip.Is4()
}

// withUPnPDialContext attaches a separate cancellation context for TCP dial, TLS handshake,
// and pre-first-write gating so pre-send steps abort immediately on seal/cancel without
// shortening post-send convergence waiting.
func withUPnPDialContext(ctx, dialCtx context.Context) context.Context {
	return context.WithValue(ctx, upnpDialCtxKey{}, dialCtx)
}

func upnpDialContext(reqCtx context.Context) context.Context {
	if override, ok := reqCtx.Value(upnpDialCtxKey{}).(context.Context); ok && override != nil {
		return override
	}
	return reqCtx
}

func isSafeLocalUPnPAddr(ip netip.Addr) bool {
	ip = ip.Unmap()
	if !ip.Is4() || !ip.IsValid() {
		return false
	}
	// Production SSRF guard: strictly LAN private (RFC1918) or IPv4 link-local ONLY.
	return ip.IsPrivate() || ip.IsLinkLocalUnicast()
}

func isSafeLocalUPnPURL(raw string) (*url.URL, bool) {
	u, err := url.Parse(strings.TrimSpace(raw))
	if err != nil || u.Host == "" || u.User != nil {
		return nil, false
	}
	scheme := strings.ToLower(u.Scheme)
	if scheme != "http" && scheme != "https" {
		return nil, false
	}
	if p := u.Port(); p != "" {
		n, perr := strconv.Atoi(p)
		if perr != nil || n < 1 || n > 65535 {
			return nil, false
		}
	}
	ip, err := netip.ParseAddr(u.Hostname())
	if err != nil || !isSafeLocalUPnPAddr(ip) {
		return nil, false
	}
	return u, true
}

// canonicalUPnPURL normalizes an HTTP/HTTPS UPnP URL to the exact wire target:
// lowercase scheme, literal IPv4, decimal numeric port (omitting default 80/443),
// escaped path, raw query, and NO #fragment.
func canonicalUPnPURL(u *url.URL) string {
	if u == nil {
		return ""
	}
	scheme := strings.ToLower(u.Scheme)
	host := u.Hostname()
	port := u.Port()
	if port != "" {
		if n, err := strconv.Atoi(port); err == nil && n >= 1 && n <= 65535 {
			port = strconv.Itoa(n)
		}
	}
	isDefault := (scheme == "http" && (port == "" || port == "80")) ||
		(scheme == "https" && (port == "" || port == "443"))
	hostPort := host
	if !isDefault && port != "" {
		hostPort = net.JoinHostPort(host, port)
	}
	path := u.EscapedPath()
	if path == "" {
		path = "/"
	}
	out := scheme + "://" + hostPort + path
	if u.RawQuery != "" {
		out += "?" + u.RawQuery
	}
	return out
}

func canonicalUPnPURLString(raw string) string {
	u, err := url.Parse(strings.TrimSpace(raw))
	if err != nil || u.Host == "" {
		return strings.TrimSpace(raw)
	}
	return canonicalUPnPURL(u)
}

func validateUPnPURL(raw string, expectedSourceIP netip.Addr) (*url.URL, error) {
	u, ok := isSafeLocalUPnPURL(raw)
	if !ok {
		return nil, fmt.Errorf("disallowed upnp endpoint %q", raw)
	}
	if !expectedSourceIP.IsValid() || !isSafeLocalUPnPAddr(expectedSourceIP) {
		return nil, fmt.Errorf("disallowed upnp source ip %s", expectedSourceIP)
	}
	hostIP, err := netip.ParseAddr(u.Hostname())
	if err != nil || hostIP.Unmap() != expectedSourceIP.Unmap() {
		return nil, fmt.Errorf("upnp endpoint %q does not match source %s", raw, expectedSourceIP)
	}
	return u, nil
}

func safeUPnPDialContext(ctx context.Context, _, addr string) (net.Conn, error) {
	host, _, err := net.SplitHostPort(addr)
	if err != nil {
		return nil, preSendDialError{err: fmt.Errorf("invalid upnp dial address %q: %w", addr, err)}
	}
	ip, err := netip.ParseAddr(host)
	if err != nil || !isSafeLocalUPnPAddr(ip) {
		return nil, preSendDialError{err: fmt.Errorf("%w: %q", errUPnPDialBlocked, host)}
	}
	localIP, ok := upnpLocalIPFromContext(ctx)
	if !ok {
		return nil, preSendDialError{err: errors.New("missing local ipv4 binding for upnp dial")}
	}
	dialCtx := upnpDialContext(ctx)
	if err := dialCtx.Err(); err != nil {
		return nil, preSendDialError{err: err}
	}
	d := &net.Dialer{
		Timeout:   1200 * time.Millisecond,
		LocalAddr: &net.TCPAddr{IP: localIP.AsSlice(), Port: 0},
	}
	conn, err := d.DialContext(dialCtx, "tcp4", addr)
	if err != nil {
		return nil, preSendDialError{err: err}
	}
	return conn, nil
}

func wrapPreSendPlainDial(baseDial func(ctx context.Context, network, addr string) (net.Conn, error)) func(ctx context.Context, network, addr string) (net.Conn, error) {
	return func(ctx context.Context, network, addr string) (net.Conn, error) {
		dialCtx := upnpDialContext(ctx)
		if err := dialCtx.Err(); err != nil {
			return nil, preSendDialError{err: err}
		}
		conn, err := baseDial(ctx, network, addr)
		if err != nil {
			return nil, err
		}
		return &preSendGateConn{Conn: conn, dialCtx: dialCtx}, nil
	}
}

func wrapPreSendTLSDial(baseDial func(ctx context.Context, network, addr string) (net.Conn, error)) func(ctx context.Context, network, addr string) (net.Conn, error) {
	return wrapPreSendTLSDialWithTimeout(baseDial, defaultUPnPTLSHandshakeTimeout)
}

func wrapPreSendTLSDialWithTimeout(
	baseDial func(ctx context.Context, network, addr string) (net.Conn, error),
	handshakeTimeout time.Duration,
) func(ctx context.Context, network, addr string) (net.Conn, error) {
	if handshakeTimeout <= 0 {
		handshakeTimeout = defaultUPnPTLSHandshakeTimeout
	}
	return func(ctx context.Context, network, addr string) (net.Conn, error) {
		dialCtx := upnpDialContext(ctx)
		if err := dialCtx.Err(); err != nil {
			return nil, preSendDialError{err: err}
		}
		rawConn, err := baseDial(ctx, network, addr)
		if err != nil {
			return nil, err
		}
		host, _, _ := net.SplitHostPort(addr)
		tlsConn := tls.Client(rawConn, &tls.Config{ServerName: host})
		hsCtx, hsCancel := context.WithTimeout(dialCtx, handshakeTimeout)
		defer hsCancel()
		if err := tlsConn.HandshakeContext(hsCtx); err != nil {
			_ = rawConn.Close()
			return nil, preSendDialError{err: err}
		}
		if err := dialCtx.Err(); err != nil {
			_ = tlsConn.Close()
			return nil, preSendDialError{err: err}
		}
		return &preSendGateConn{Conn: tlsConn, dialCtx: dialCtx}, nil
	}
}

func newPortMapperHTTPClient(dialContext func(ctx context.Context, network, addr string) (net.Conn, error)) *http.Client {
	if dialContext == nil {
		dialContext = safeUPnPDialContext
	}
	tr := &http.Transport{
		Proxy:               nil,  // Never inherit HTTP_PROXY/HTTPS_PROXY for LAN router calls.
		DisableKeepAlives:   true, // Probe client never reuses sockets across networks/localIPs.
		DialContext:         wrapPreSendPlainDial(dialContext),
		DialTLSContext:      wrapPreSendTLSDial(dialContext),
		TLSHandshakeTimeout: 1200 * time.Millisecond,
	}
	return &http.Client{
		Transport: tr,
		CheckRedirect: func(*http.Request, []*http.Request) error {
			return errUPnPRedirectForbidden
		},
	}
}

// newScopedUPnPHTTPClient creates a short-lived per-teardown HTTP client with keep-alive
// enabled so GET rootDesc.xml + optional GetSpecificPortMappingEntry + DeletePortMapping
// reuse the same localIP-bound TCP connection when host:port matches.
func newScopedUPnPHTTPClient(dialContext func(ctx context.Context, network, addr string) (net.Conn, error)) *http.Client {
	if dialContext == nil {
		dialContext = safeUPnPDialContext
	}
	tr := &http.Transport{
		Proxy:               nil,
		DisableKeepAlives:   false,
		MaxIdleConns:        2,
		MaxIdleConnsPerHost: 1,
		IdleConnTimeout:     5 * time.Second,
		DialContext:         wrapPreSendPlainDial(dialContext),
		DialTLSContext:      wrapPreSendTLSDial(dialContext),
		TLSHandshakeTimeout: 1200 * time.Millisecond,
	}
	return &http.Client{
		Transport: tr,
		CheckRedirect: func(*http.Request, []*http.Request) error {
			return errUPnPRedirectForbidden
		},
	}
}

func readBoundedBody(r io.Reader, limit int64) ([]byte, error) {
	raw, err := io.ReadAll(io.LimitReader(r, limit+1))
	if err != nil {
		return nil, err
	}
	if int64(len(raw)) > limit {
		return nil, fmt.Errorf("upnp response exceeds %d bytes", limit)
	}
	return raw, nil
}

func upnpSOAPCallWithClient(ctx context.Context, client *http.Client, controlURL, serviceType, action, bodyXML string) (int, []byte, error) {
	envelope := fmt.Sprintf(
		`<?xml version="1.0"?><s:Envelope xmlns:s="%s" s:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/"><s:Body><u:%s xmlns:u="%s">%s</u:%s></s:Body></s:Envelope>`,
		soapEnvelopeNS, action, serviceType, bodyXML, action,
	)
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, controlURL, strings.NewReader(envelope))
	if err != nil {
		return 0, nil, preSendDialError{err: err}
	}
	req.Header.Set("Content-Type", `text/xml; charset="utf-8"`)
	req.Header.Set("SOAPACTION", fmt.Sprintf(`"%s#%s"`, serviceType, action))

	resp, err := client.Do(req)
	if err != nil {
		return 0, nil, err
	}
	defer resp.Body.Close()
	raw, err := readBoundedBody(resp.Body, maxUPnPSOAPResponseBytes)
	if err != nil {
		return resp.StatusCode, nil, err
	}
	return resp.StatusCode, raw, nil
}
