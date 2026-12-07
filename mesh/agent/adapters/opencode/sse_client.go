package opencode

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"math"
	"mime"
	"net"
	"net/http"
	"net/netip"
	"net/url"
	"strconv"
	"strings"
	"sync"
	"time"

	"sshmon/mesh/agent"
	"sshmon/mesh/proto"
)

const (
	// DefaultMaxSSEEventBytes bounds both a single SSE line and the combined
	// multi-line data payload of one SSE event (avoiding bufio.Scanner's 64 KiB
	// token limit while preventing unbounded memory growth).
	DefaultMaxSSEEventBytes = 2 * 1024 * 1024
	// DefaultMaxResponseBytes bounds non-streaming HTTP responses (/doc and reply).
	DefaultMaxResponseBytes = 2 * 1024 * 1024
	// DefaultInitialBackoff is the initial SSE reconnect delay.
	DefaultInitialBackoff = 250 * time.Millisecond
	// DefaultMaxBackoff caps exponential SSE reconnect delays.
	DefaultMaxBackoff = 5 * time.Second
	// DefaultReplyTimeout applies to ReplyPermission and DetectReplyRoute when
	// the caller's context does not carry a shorter deadline.
	DefaultReplyTimeout = 15 * time.Second

	sseReadBufferSize    = 16 * 1024
	maxRetainedSSEBufCap = 64 * 1024
	maxSSEEventTypeBytes = 256
	maxSSEEventIDBytes   = 1024
	maxErrorBodyBytes    = 4096
)

// Sentinel errors emitted by SSEClient.
var (
	ErrUnauthorized    = errors.New("opencode server rejected credentials")
	ErrEventTooLarge   = errors.New("opencode SSE event exceeds size limit")
	ErrNonLoopbackURL  = errors.New("opencode base URL must target loopback")
	ErrRedirectBlocked = errors.New("opencode HTTP redirects are forbidden")
)

// ReplyRouteStyle selects the OpenCode permission reply REST endpoint format.
type ReplyRouteStyle string

const (
	// ReplyRouteV1 uses POST /permission/{requestID}/reply (PermissionNext).
	ReplyRouteV1 ReplyRouteStyle = "v1"
	// ReplyRouteLegacy uses POST /session/{sessionID}/permissions/{permissionID}.
	ReplyRouteLegacy ReplyRouteStyle = "legacy"
)

// Valid reports whether s is a supported ReplyRouteStyle.
func (s ReplyRouteStyle) Valid() bool {
	return s == ReplyRouteV1 || s == ReplyRouteLegacy
}

// SSEClientConfig configures a loopback-only pure-stdlib OpenCode HTTP/SSE client.
type SSEClientConfig struct {
	BaseURL          string
	Username         string
	Password         string
	Adapter          *Adapter
	RouteStyle       ReplyRouteStyle
	MaxEventBytes    int
	MaxResponseBytes int64
	InitialBackoff   time.Duration
	MaxBackoff       time.Duration
	MaxReconnects    int
	ReplyTimeout     time.Duration
	// Transport optionally overrides the HTTP RoundTripper (primarily for
	// offline tests). If a custom *http.Transport is supplied, its Proxy MUST
	// be nil (N10 invariant); if it omits DialContext/Dial/DialTLSContext,
	// NewSSEClient clones it and installs loopbackOnlyDialContext to preserve
	// DNS-rebinding protection for localhost.
	Transport http.RoundTripper
	OnError   func(error)
	Sleep     func(ctx context.Context, d time.Duration) error
}

// SSEClient communicates with OpenCode's embedded HTTP/SSE server over loopback
// strictly bypassing host proxies (N10 invariant) and blocking all redirects.
type SSEClient struct {
	baseURL          string
	parsedBaseURL    *url.URL
	username         string
	password         string
	adapter          *Adapter
	client           *http.Client
	maxEventBytes    int
	maxResponseBytes int64
	initialBackoff   time.Duration
	maxBackoff       time.Duration
	maxReconnects    int
	replyTimeout     time.Duration
	onError          func(error)
	sleep            func(ctx context.Context, d time.Duration) error

	mu         sync.RWMutex
	routeStyle ReplyRouteStyle
}

type ipLookupFunc func(ctx context.Context, network, host string) ([]netip.Addr, error)

// ValidateLoopbackBaseURL enforces the N10 loopback invariant on OpenCode base
// URLs, rejecting non-loopback hosts, DNS names other than localhost, scoped
// IPv6 zones, userinfo credentials, query strings, fragments, and path traversal.
func ValidateLoopbackBaseURL(raw string) (*url.URL, string, error) {
	s := strings.TrimSpace(raw)
	if s == "" {
		return nil, "", fmt.Errorf("%w: base URL is required", ErrNonLoopbackURL)
	}
	if containsControlChar(s) {
		return nil, "", fmt.Errorf("%w: base URL contains control characters", ErrNonLoopbackURL)
	}
	if strings.ContainsAny(s, "?#") {
		return nil, "", fmt.Errorf("%w: query and fragment components are not permitted", ErrNonLoopbackURL)
	}
	u, err := url.Parse(s)
	if err != nil {
		return nil, "", fmt.Errorf("%w: malformed URL", ErrNonLoopbackURL)
	}
	scheme := strings.ToLower(u.Scheme)
	if scheme != "http" && scheme != "https" {
		return nil, "", fmt.Errorf("%w: scheme must be http or https, got %q", ErrNonLoopbackURL, u.Scheme)
	}
	u.Scheme = scheme
	if u.User != nil {
		return nil, "", fmt.Errorf("%w: userinfo credentials are not permitted in URL", ErrNonLoopbackURL)
	}
	if u.RawQuery != "" || u.ForceQuery || u.Fragment != "" {
		return nil, "", fmt.Errorf("%w: query and fragment components are not permitted", ErrNonLoopbackURL)
	}
	host := u.Hostname()
	if host == "" {
		return nil, "", fmt.Errorf("%w: host is required", ErrNonLoopbackURL)
	}
	if port := u.Port(); port != "" {
		n, convErr := strconv.Atoi(port)
		if convErr != nil || n < 1 || n > 65535 {
			return nil, "", fmt.Errorf("%w: invalid port %q", ErrNonLoopbackURL, port)
		}
	}
	if !strings.EqualFold(host, "localhost") {
		addr, parseErr := netip.ParseAddr(host)
		if parseErr != nil || addr.Zone() != "" || !addr.Unmap().IsLoopback() {
			return nil, "", fmt.Errorf("%w: got host %q", ErrNonLoopbackURL, host)
		}
	}
	for _, seg := range strings.Split(u.Path, "/") {
		if seg == ".." {
			return nil, "", fmt.Errorf("%w: path traversal is not permitted", ErrNonLoopbackURL)
		}
	}
	u.Path = strings.TrimRight(u.Path, "/")
	u.RawPath = strings.TrimRight(u.RawPath, "/")
	return u, strings.TrimRight(u.String(), "/"), nil
}

// newLoopbackTransport constructs an http.Transport dedicated to OpenCode's
// local embedded server.
//
// N10 HARD INVARIANT: Proxy is explicitly nil (never http.ProxyFromEnvironment)
// so loopback traffic is never hijacked by host proxies, while HTTP_PROXY /
// HTTPS_PROXY / ALL_PROXY / NO_PROXY remain completely untouched.
func newLoopbackTransport(lookup ipLookupFunc) *http.Transport {
	if lookup == nil {
		lookup = net.DefaultResolver.LookupNetIP
	}
	dialer := &net.Dialer{
		Timeout:   5 * time.Second,
		KeepAlive: 30 * time.Second,
	}
	return &http.Transport{
		Proxy:                 nil,
		DialContext:           loopbackOnlyDialContext(dialer, lookup),
		ForceAttemptHTTP2:     false,
		MaxIdleConns:          4,
		IdleConnTimeout:       30 * time.Second,
		ResponseHeaderTimeout: 0, // SSE stream stays open; short RPCs use context deadlines
		ExpectContinueTimeout: 1 * time.Second,
	}
}

func loopbackOnlyDialContext(dialer *net.Dialer, lookup ipLookupFunc) func(ctx context.Context, network, address string) (net.Conn, error) {
	return func(ctx context.Context, network, address string) (net.Conn, error) {
		host, port, err := net.SplitHostPort(address)
		if err != nil {
			return nil, fmt.Errorf("invalid dial address %q: %w", address, err)
		}
		if addr, parseErr := netip.ParseAddr(host); parseErr == nil {
			if addr.Zone() != "" || !addr.Unmap().IsLoopback() {
				return nil, fmt.Errorf("%w: refusing dial target %q", ErrNonLoopbackURL, host)
			}
			return dialer.DialContext(ctx, network, net.JoinHostPort(addr.Unmap().String(), port))
		}
		if !strings.EqualFold(host, "localhost") {
			return nil, fmt.Errorf("%w: refusing non-localhost host %q", ErrNonLoopbackURL, host)
		}
		ips, err := lookup(ctx, "ip", host)
		if err != nil {
			return nil, fmt.Errorf("resolve loopback host %q: %w", host, err)
		}
		if len(ips) == 0 {
			return nil, fmt.Errorf("%w: no IP addresses resolved for %q", ErrNonLoopbackURL, host)
		}
		for _, ip := range ips {
			if ip.Zone() != "" || !ip.Unmap().IsLoopback() {
				return nil, fmt.Errorf("%w: host %q resolved to non-loopback address %s", ErrNonLoopbackURL, host, ip)
			}
		}
		var lastErr error
		for _, ip := range ips {
			conn, dialErr := dialer.DialContext(ctx, network, net.JoinHostPort(ip.Unmap().String(), port))
			if dialErr == nil {
				return conn, nil
			}
			lastErr = dialErr
		}
		return nil, lastErr
	}
}

// NewSSEClient validates cfg and creates a loopback-only OpenCode HTTP/SSE client.
func NewSSEClient(cfg SSEClientConfig) (*SSEClient, error) {
	parsed, normalized, err := ValidateLoopbackBaseURL(cfg.BaseURL)
	if err != nil {
		return nil, err
	}

	username := strings.TrimSpace(cfg.Username)
	if username == "" {
		username = DefaultServerUsername
	}
	if err := validateBasicAuthUsername(username); err != nil {
		return nil, err
	}
	if err := validateBasicAuthPassword(cfg.Password); err != nil {
		return nil, err
	}

	routeStyle := cfg.RouteStyle
	if routeStyle == "" {
		routeStyle = ReplyRouteV1
	}
	if !routeStyle.Valid() {
		return nil, fmt.Errorf("invalid reply route style %q", cfg.RouteStyle)
	}

	adp := cfg.Adapter
	if adp == nil {
		adp, err = New()
		if err != nil {
			return nil, err
		}
	}

	maxEvent := cfg.MaxEventBytes
	if maxEvent <= 0 {
		maxEvent = DefaultMaxSSEEventBytes
	}
	maxResp := cfg.MaxResponseBytes
	if maxResp <= 0 {
		maxResp = DefaultMaxResponseBytes
	}
	initBackoff := cfg.InitialBackoff
	if initBackoff <= 0 {
		initBackoff = DefaultInitialBackoff
	}
	maxBackoff := cfg.MaxBackoff
	if maxBackoff <= 0 {
		maxBackoff = DefaultMaxBackoff
	}
	if maxBackoff < initBackoff {
		maxBackoff = initBackoff
	}
	replyTimeout := cfg.ReplyTimeout
	if replyTimeout <= 0 {
		replyTimeout = DefaultReplyTimeout
	}

	transport := cfg.Transport
	if transport == nil {
		transport = newLoopbackTransport(net.DefaultResolver.LookupNetIP)
	} else if ht, ok := transport.(*http.Transport); ok {
		if ht.Proxy != nil {
			return nil, errors.New("custom http.Transport must set Proxy: nil (N10 invariant)")
		}
		if ht.DialContext == nil && ht.Dial == nil && ht.DialTLSContext == nil {
			cloned := ht.Clone()
			cloned.Proxy = nil
			cloned.DialContext = loopbackOnlyDialContext(&net.Dialer{
				Timeout:   5 * time.Second,
				KeepAlive: 30 * time.Second,
			}, net.DefaultResolver.LookupNetIP)
			transport = cloned
		}
	}

	sleepFn := cfg.Sleep
	if sleepFn == nil {
		sleepFn = sleepWithContext
	}

	httpClient := &http.Client{
		Transport: transport,
		CheckRedirect: func(*http.Request, []*http.Request) error {
			return http.ErrUseLastResponse
		},
	}

	return &SSEClient{
		baseURL:          normalized,
		parsedBaseURL:    parsed,
		username:         username,
		password:         cfg.Password,
		adapter:          adp,
		client:           httpClient,
		maxEventBytes:    maxEvent,
		maxResponseBytes: maxResp,
		initialBackoff:   initBackoff,
		maxBackoff:       maxBackoff,
		maxReconnects:    cfg.MaxReconnects,
		replyTimeout:     replyTimeout,
		onError:          cfg.OnError,
		sleep:            sleepFn,
		routeStyle:       routeStyle,
	}, nil
}

// RouteStyle returns the active permission reply endpoint format.
func (c *SSEClient) RouteStyle() ReplyRouteStyle {
	c.mu.RLock()
	defer c.mu.RUnlock()
	return c.routeStyle
}

// SetRouteStyle updates the permission reply endpoint format.
func (c *SSEClient) SetRouteStyle(style ReplyRouteStyle) error {
	if !style.Valid() {
		return fmt.Errorf("invalid reply route style %q", style)
	}
	c.mu.Lock()
	defer c.mu.Unlock()
	c.routeStyle = style
	return nil
}

// EventHandler receives canonical proto.AgentEvent values translated from SSE.
// Returning a non-nil error stops WatchEvents immediately with that error.
type EventHandler func(ctx context.Context, ev proto.AgentEvent) error

// WatchEvents connects to GET /global/event, parses multi-line SSE frames using
// bufio.Reader (no 64 KiB Scanner limit; bounded by MaxEventBytes), translates
// each event through Adapter.TranslateInbound, skips benign non-canonical noise,
// and reconnects with bounded exponential backoff until ctx is canceled,
// HTTP 401/403 or a 3xx redirect occurs, handler returns an error, or
// MaxReconnects (when > 0) is exhausted.
func (c *SSEClient) WatchEvents(ctx context.Context, handler EventHandler) error {
	if handler == nil {
		return errors.New("event handler is required")
	}

	backoff := c.initialBackoff
	var lastEventID string
	reconnects := 0

	for {
		if err := ctx.Err(); err != nil {
			return err
		}

		res, err := c.watchOnce(ctx, lastEventID, handler)
		if res.hasLastID {
			lastEventID = res.lastEventID
		}
		if res.serverRetry > 0 {
			backoff = clampDuration(res.serverRetry, c.initialBackoff, c.maxBackoff)
		}
		if err == nil {
			// Clean EOF from server; treat as reconnectable disconnect.
			err = io.EOF
		}

		if ctx.Err() != nil {
			return ctx.Err()
		}
		if res.fatal {
			return err
		}

		if res.deliveredAny && res.serverRetry == 0 {
			backoff = c.initialBackoff
		}
		c.reportError(err)

		if c.maxReconnects > 0 && reconnects >= c.maxReconnects {
			return err
		}
		reconnects++

		wait := backoff
		if err := c.sleep(ctx, wait); err != nil {
			return err
		}
		backoff = nextBackoff(backoff, c.maxBackoff)
	}
}

type watchAttemptResult struct {
	lastEventID  string
	hasLastID    bool
	serverRetry  time.Duration
	deliveredAny bool
	fatal        bool
}

func (c *SSEClient) watchOnce(ctx context.Context, lastEventID string, handler EventHandler) (watchAttemptResult, error) {
	reqURL := c.buildPathURL("/global/event", "/global/event")
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, c.baseURL, nil)
	if err != nil {
		return watchAttemptResult{fatal: true}, err
	}
	req.URL = reqURL
	req.Header.Set("Accept", "text/event-stream")
	req.Header.Set("Cache-Control", "no-cache")
	if lastEventID != "" && !containsControlChar(lastEventID) {
		req.Header.Set("Last-Event-ID", lastEventID)
	}
	c.applyAuth(req)

	resp, err := c.client.Do(req)
	if err != nil {
		return watchAttemptResult{}, fmt.Errorf("connect /global/event: %w", err)
	}
	defer resp.Body.Close()

	switch {
	case resp.StatusCode == http.StatusUnauthorized || resp.StatusCode == http.StatusForbidden:
		_, _ = readBounded(resp.Body, maxErrorBodyBytes)
		return watchAttemptResult{fatal: true}, fmt.Errorf("%w: HTTP %d", ErrUnauthorized, resp.StatusCode)
	case resp.StatusCode >= 300 && resp.StatusCode < 400:
		_, _ = readBounded(resp.Body, maxErrorBodyBytes)
		return watchAttemptResult{fatal: true}, fmt.Errorf("%w: HTTP %d", ErrRedirectBlocked, resp.StatusCode)
	case resp.StatusCode != http.StatusOK:
		snippet := readErrorSnippet(resp.Body)
		if snippet != "" {
			return watchAttemptResult{}, fmt.Errorf("SSE HTTP %d: %s", resp.StatusCode, snippet)
		}
		return watchAttemptResult{}, fmt.Errorf("SSE HTTP %d", resp.StatusCode)
	}

	if ct := strings.TrimSpace(resp.Header.Get("Content-Type")); ct != "" {
		mediaType, _, parseErr := mime.ParseMediaType(ct)
		if parseErr != nil || !strings.EqualFold(mediaType, "text/event-stream") {
			return watchAttemptResult{}, fmt.Errorf("unexpected SSE Content-Type %q", ct)
		}
	}

	return c.consumeSSEStream(ctx, resp.Body, lastEventID, handler)
}

func (c *SSEClient) consumeSSEStream(ctx context.Context, body io.Reader, initialLastID string, handler EventHandler) (watchAttemptResult, error) {
	br := bufio.NewReaderSize(body, sseReadBufferSize)
	res := watchAttemptResult{lastEventID: initialLastID}

	var (
		dataBuf   bytes.Buffer
		hasData   bool
		eventType string
		firstLine = true
		prevCR    bool
	)

	dispatch := func() (bool, error) {
		if !hasData {
			eventType = ""
			return false, nil
		}
		payload := append([]byte(nil), dataBuf.Bytes()...)
		if dataBuf.Cap() > maxRetainedSSEBufCap {
			dataBuf = bytes.Buffer{}
		} else {
			dataBuf.Reset()
		}
		hasData = false
		_ = eventType
		eventType = ""

		if len(bytes.TrimSpace(payload)) == 0 {
			return false, nil
		}
		ev, err := c.adapter.TranslateInbound(payload, agent.InboundSSE)
		if err != nil {
			c.reportError(fmt.Errorf("translate SSE event: %w", err))
			return false, nil
		}
		if ev == nil {
			return false, nil
		}
		res.deliveredAny = true
		if err := handler(ctx, *ev); err != nil {
			return true, err
		}
		return false, nil
	}

	const dataPrefixLen = len("data: ")
	maxLineBytes := c.maxEventBytes
	if maxLineBytes <= math.MaxInt-dataPrefixLen {
		maxLineBytes += dataPrefixLen
	} else {
		maxLineBytes = math.MaxInt
	}

	for {
		if err := ctx.Err(); err != nil {
			return res, err
		}
		line, eof, err := readSSELine(br, maxLineBytes, firstLine, &prevCR)
		firstLine = false
		if err != nil {
			if errors.Is(err, io.EOF) {
				return res, io.EOF
			}
			return res, err
		}

		if line == "" {
			if handlerErr, derr := dispatch(); derr != nil {
				res.fatal = handlerErr
				return res, derr
			}
			if eof {
				return res, io.EOF
			}
			continue
		}

		// Per WHATWG SSE spec, lines beginning with ':' are comments/keepalives.
		if line[0] == ':' {
			if eof {
				return res, io.EOF
			}
			continue
		}

		field, value := line, ""
		if idx := strings.IndexByte(line, ':'); idx >= 0 {
			field = line[:idx]
			value = line[idx+1:]
			if strings.HasPrefix(value, " ") {
				value = value[1:]
			}
		}

		switch field {
		case "data":
			extra := len(value)
			if hasData {
				extra++ // joining '\n'
			}
			if dataBuf.Len()+extra > c.maxEventBytes {
				return res, fmt.Errorf("%w: limit %d bytes", ErrEventTooLarge, c.maxEventBytes)
			}
			if hasData {
				dataBuf.WriteByte('\n')
			}
			dataBuf.WriteString(value)
			hasData = true
		case "event":
			if len(value) <= maxSSEEventTypeBytes {
				eventType = value
			}
		case "id":
			// Per SSE spec, ignore IDs containing NUL.
			if !strings.ContainsRune(value, '\x00') && len(value) <= maxSSEEventIDBytes {
				res.lastEventID = value
				res.hasLastID = true
			}
		case "retry":
			if ms, ok := parseASCIIUint(value); ok {
				res.serverRetry = clampDuration(time.Duration(ms)*time.Millisecond, c.initialBackoff, c.maxBackoff)
			}
		}

		if eof {
			// Per WHATWG SSE spec, an unterminated trailing event (missing blank
			// line before EOF) is discarded rather than partially dispatched.
			return res, io.EOF
		}
	}
}

// ReplyPermission sends a permission decision to OpenCode's loopback REST API
// using the configured RouteStyle (v1 /permission/{requestID}/reply or legacy
// /session/{sessionID}/permissions/{permissionID}), safely URL-path-escaping
// identifiers and preserving raw escaped segments.
func (c *SSEClient) ReplyPermission(ctx context.Context, replyInfo ReplyInfo, decision proto.ApprovalDecision) error {
	if err := validatePathSegmentID(replyInfo.RequestID); err != nil {
		return fmt.Errorf("invalid reply requestID: %w", err)
	}
	style := c.RouteStyle()
	if style == ReplyRouteLegacy {
		if err := validatePathSegmentID(replyInfo.SessionID); err != nil {
			return fmt.Errorf("invalid reply sessionID for legacy route: %w", err)
		}
	}

	approvalID := firstNonEmpty(replyInfo.ApprovalID, decision.ApprovalID)
	env := proto.ApprovalEnvelope{
		ApprovalID: approvalID,
		AgentKind:  proto.AgentKindOpenCode,
	}
	if cached, ok := c.adapter.lookupApprovalDecisionMeta(approvalID); ok {
		env.SessionID = cached.canonicalSessionID
		env.PolicyTier = cached.policyTier
		env.ExpiresAtUnixMs = cached.expiresAtUnixMs
		env.Status = proto.ApprovalPending
	}
	body, _, err := c.adapter.TranslateDecision(env, decision)
	if err != nil {
		return err
	}

	var decodedPath, escapedPath string
	switch style {
	case ReplyRouteV1:
		decodedPath = "/permission/" + replyInfo.RequestID + "/reply"
		escapedPath = "/permission/" + url.PathEscape(replyInfo.RequestID) + "/reply"
	case ReplyRouteLegacy:
		decodedPath = "/session/" + replyInfo.SessionID + "/permissions/" + replyInfo.RequestID
		escapedPath = "/session/" + url.PathEscape(replyInfo.SessionID) + "/permissions/" + url.PathEscape(replyInfo.RequestID)
	default:
		return fmt.Errorf("unsupported reply route style %q", style)
	}

	reqCtx, cancel := withDefaultTimeout(ctx, c.replyTimeout)
	defer cancel()

	target := c.buildPathURL(decodedPath, escapedPath)
	req, err := http.NewRequestWithContext(reqCtx, http.MethodPost, c.baseURL, bytes.NewReader(body))
	if err != nil {
		return err
	}
	req.URL = target
	req.Header.Set("Content-Type", "application/json; charset=utf-8")
	req.Header.Set("Accept", "application/json")
	c.applyAuth(req)

	resp, err := c.client.Do(req)
	if err != nil {
		return fmt.Errorf("post permission reply: %w", err)
	}
	defer resp.Body.Close()

	switch {
	case resp.StatusCode == http.StatusUnauthorized || resp.StatusCode == http.StatusForbidden:
		_, _ = readBounded(resp.Body, maxErrorBodyBytes)
		return fmt.Errorf("%w: HTTP %d", ErrUnauthorized, resp.StatusCode)
	case resp.StatusCode >= 300 && resp.StatusCode < 400:
		_, _ = readBounded(resp.Body, maxErrorBodyBytes)
		return fmt.Errorf("%w: HTTP %d", ErrRedirectBlocked, resp.StatusCode)
	case resp.StatusCode < 200 || resp.StatusCode >= 300:
		snippet := readErrorSnippet(resp.Body)
		if snippet != "" {
			return fmt.Errorf("permission reply failed with HTTP %d: %s", resp.StatusCode, snippet)
		}
		return fmt.Errorf("permission reply failed with HTTP %d", resp.StatusCode)
	}

	_, _ = readBounded(resp.Body, c.maxResponseBytes)
	return nil
}

// DetectReplyRoute fetches OpenCode's OpenAPI 3.x schema from GET /doc,
// discovers whether the server exposes PermissionNext's v1 reply endpoint
// (/permission/{requestID}/reply) or the legacy endpoint
// (/session/{id}/permissions/{permissionID}), updates the client's RouteStyle,
// and returns the selected style.
func (c *SSEClient) DetectReplyRoute(ctx context.Context) (ReplyRouteStyle, error) {
	reqCtx, cancel := withDefaultTimeout(ctx, c.replyTimeout)
	defer cancel()

	target := c.buildPathURL("/doc", "/doc")
	req, err := http.NewRequestWithContext(reqCtx, http.MethodGet, c.baseURL, nil)
	if err != nil {
		return "", err
	}
	req.URL = target
	req.Header.Set("Accept", "application/json")
	c.applyAuth(req)

	resp, err := c.client.Do(req)
	if err != nil {
		return "", fmt.Errorf("fetch /doc OpenAPI schema: %w", err)
	}
	defer resp.Body.Close()

	switch {
	case resp.StatusCode == http.StatusUnauthorized || resp.StatusCode == http.StatusForbidden:
		_, _ = readBounded(resp.Body, maxErrorBodyBytes)
		return "", fmt.Errorf("%w: HTTP %d", ErrUnauthorized, resp.StatusCode)
	case resp.StatusCode >= 300 && resp.StatusCode < 400:
		_, _ = readBounded(resp.Body, maxErrorBodyBytes)
		return "", fmt.Errorf("%w: HTTP %d", ErrRedirectBlocked, resp.StatusCode)
	case resp.StatusCode != http.StatusOK:
		snippet := readErrorSnippet(resp.Body)
		if snippet != "" {
			return "", fmt.Errorf("fetch /doc returned HTTP %d: %s", resp.StatusCode, snippet)
		}
		return "", fmt.Errorf("fetch /doc returned HTTP %d", resp.StatusCode)
	}

	raw, err := readBounded(resp.Body, c.maxResponseBytes)
	if err != nil {
		return "", fmt.Errorf("read /doc OpenAPI schema: %w", err)
	}

	style, err := DetectReplyRouteFromOpenAPI(raw)
	if err != nil {
		return "", err
	}
	_ = c.SetRouteStyle(style)
	return style, nil
}

// DetectReplyRouteFromOpenAPI inspects a raw OpenAPI JSON document and prefers
// ReplyRouteV1 (/permission/{param}/reply POST) over ReplyRouteLegacy
// (/session/{param}/permissions/{param} POST).
func DetectReplyRouteFromOpenAPI(raw []byte) (ReplyRouteStyle, error) {
	var doc struct {
		Paths map[string]map[string]json.RawMessage `json:"paths"`
	}
	if err := decodeSingleJSON(bytes.TrimSpace(raw), &doc); err != nil {
		return "", fmt.Errorf("decode OpenAPI document: %w", err)
	}
	if len(doc.Paths) == 0 {
		return "", errors.New("OpenAPI document contains no paths")
	}

	hasLegacy := false
	for p, ops := range doc.Paths {
		if !hasPostOperation(ops) {
			continue
		}
		if matchV1ReplyPath(p) {
			return ReplyRouteV1, nil
		}
		if matchLegacyReplyPath(p) {
			hasLegacy = true
		}
	}
	if hasLegacy {
		return ReplyRouteLegacy, nil
	}
	return "", errors.New("no supported OpenCode permission reply route found in OpenAPI schema")
}

func hasPostOperation(ops map[string]json.RawMessage) bool {
	for method, body := range ops {
		if strings.EqualFold(strings.TrimSpace(method), http.MethodPost) {
			trimmed := bytes.TrimSpace(body)
			if len(trimmed) > 0 && trimmed[0] == '{' {
				return true
			}
		}
	}
	return false
}

func matchV1ReplyPath(p string) bool {
	parts := strings.Split(strings.Trim(strings.TrimSpace(p), "/"), "/")
	return len(parts) == 3 && parts[0] == "permission" && isTemplateParam(parts[1]) && parts[2] == "reply"
}

func matchLegacyReplyPath(p string) bool {
	parts := strings.Split(strings.Trim(strings.TrimSpace(p), "/"), "/")
	return len(parts) == 4 && parts[0] == "session" && isTemplateParam(parts[1]) && parts[2] == "permissions" && isTemplateParam(parts[3])
}

func isTemplateParam(seg string) bool {
	return len(seg) >= 3 && seg[0] == '{' && seg[len(seg)-1] == '}' && !strings.ContainsAny(seg[1:len(seg)-1], "{}/")
}

func (c *SSEClient) applyAuth(req *http.Request) {
	if c.password != "" {
		req.SetBasicAuth(c.username, c.password)
	}
}

func (c *SSEClient) buildPathURL(decodedSuffix, escapedSuffix string) *url.URL {
	u := *c.parsedBaseURL
	u.Path = c.parsedBaseURL.Path + decodedSuffix
	baseEscaped := c.parsedBaseURL.EscapedPath()
	u.RawPath = baseEscaped + escapedSuffix
	u.RawQuery = ""
	u.ForceQuery = false
	u.Fragment = ""
	return &u
}

func (c *SSEClient) reportError(err error) {
	if err != nil && c.onError != nil {
		c.onError(err)
	}
}

// readSSELine reads a single SSE line terminated by \r\n, \n, or bare \r using
// buffered chunk scans with a strict maxBytes cap so unbounded lines without
// newlines fail fast with ErrEventTooLarge and trailing bare \r never blocks on
// a live stream waiting for a following byte.
func readSSELine(br *bufio.Reader, maxBytes int, stripBOM bool, prevCR *bool) (string, bool, error) {
	if stripBOM {
		if peek, err := br.Peek(3); err == nil && len(peek) == 3 && peek[0] == 0xEF && peek[1] == 0xBB && peek[2] == 0xBF {
			_, _ = br.Discard(3)
		}
	}
	if *prevCR {
		*prevCR = false
		b, err := br.ReadByte()
		if err != nil {
			if errors.Is(err, io.EOF) {
				return "", true, io.EOF
			}
			return "", false, err
		}
		if b != '\n' {
			_ = br.UnreadByte()
		}
	}

	var buf []byte
	for {
		n := br.Buffered()
		if n == 0 {
			if _, err := br.Peek(1); err != nil {
				if errors.Is(err, io.EOF) {
					if len(buf) == 0 {
						return "", true, io.EOF
					}
					return string(buf), true, nil
				}
				return "", false, err
			}
			n = br.Buffered()
		}
		chunk, err := br.Peek(n)
		if err != nil && len(chunk) == 0 {
			if errors.Is(err, io.EOF) {
				if len(buf) == 0 {
					return "", true, io.EOF
				}
				return string(buf), true, nil
			}
			return "", false, err
		}
		if idx := bytes.IndexAny(chunk, "\r\n"); idx >= 0 {
			if len(buf)+idx > maxBytes {
				return "", false, fmt.Errorf("%w: line exceeds %d bytes", ErrEventTooLarge, maxBytes)
			}
			buf = append(buf, chunk[:idx]...)
			term := chunk[idx]
			discard := idx + 1
			if term == '\r' {
				if idx+1 < len(chunk) && chunk[idx+1] == '\n' {
					discard++
				} else if idx+1 == len(chunk) {
					*prevCR = true
				}
			}
			_, _ = br.Discard(discard)
			return string(buf), false, nil
		}
		if len(buf)+len(chunk) > maxBytes {
			return "", false, fmt.Errorf("%w: line exceeds %d bytes", ErrEventTooLarge, maxBytes)
		}
		buf = append(buf, chunk...)
		_, _ = br.Discard(len(chunk))
	}
}

func readBounded(r io.Reader, limit int64) ([]byte, error) {
	data, err := io.ReadAll(io.LimitReader(r, limit+1))
	if err != nil {
		return nil, err
	}
	if int64(len(data)) > limit {
		return nil, fmt.Errorf("response body exceeds %d byte limit", limit)
	}
	return data, nil
}

func readErrorSnippet(r io.Reader) string {
	data, _ := io.ReadAll(io.LimitReader(r, maxErrorBodyBytes))
	return proto.RedactPreview(string(data), 160)
}

func parseASCIIUint(s string) (int64, bool) {
	if s == "" || len(s) > 12 {
		return 0, false
	}
	var n int64
	for i := 0; i < len(s); i++ {
		if s[i] < '0' || s[i] > '9' {
			return 0, false
		}
		n = n*10 + int64(s[i]-'0')
	}
	return n, true
}

func clampDuration(d, minD, maxD time.Duration) time.Duration {
	if d < minD {
		return minD
	}
	if d > maxD {
		return maxD
	}
	return d
}

func nextBackoff(cur, maxD time.Duration) time.Duration {
	if cur >= maxD {
		return maxD
	}
	if cur > maxD/2 {
		return maxD
	}
	return cur * 2
}

func withDefaultTimeout(ctx context.Context, d time.Duration) (context.Context, context.CancelFunc) {
	if d <= 0 {
		return ctx, func() {}
	}
	if deadline, ok := ctx.Deadline(); ok && time.Until(deadline) <= d {
		return ctx, func() {}
	}
	return context.WithTimeout(ctx, d)
}

func sleepWithContext(ctx context.Context, d time.Duration) error {
	if d <= 0 {
		return ctx.Err()
	}
	timer := time.NewTimer(d)
	defer timer.Stop()
	select {
	case <-ctx.Done():
		return ctx.Err()
	case <-timer.C:
		return nil
	}
}
