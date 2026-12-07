package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/netip"
	"net/url"
	"regexp"
	"strconv"
	"strings"
	"time"
	"unicode/utf8"

	"sshmon/mesh/agent"
	"sshmon/mesh/agent/transport"
	"sshmon/mesh/proto"
	"sshmon/mesh/sandbox"
)

const (
	envServerURL   = "AIRTTY_SERVER_URL"
	envAccessToken = "AIRTTY_ACCESS_TOKEN"

	defaultAuditLimit = 50
	maxAuditLimit     = 200
)

var (
	safeCLISegmentRegex = regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9._:-]{0,127}$`)
	// sandboxCommandRunner is overridden in unit tests for offline deterministic probes.
	sandboxCommandRunner agent.CommandRunner = agent.ExecRunner{}
)

func hasCLIControlChars(s string) bool {
	if !utf8.ValidString(s) {
		return true
	}
	for _, r := range s {
		if r < 0x20 || r == 0x7f {
			return true
		}
	}
	return false
}

func isSafeCLISegment(raw string) bool {
	s := strings.TrimSpace(raw)
	if s == "" || len(s) > 128 || hasCLIControlChars(s) {
		return false
	}
	if strings.Contains(s, "..") {
		return false
	}
	return safeCLISegmentRegex.MatchString(s)
}

func validateServerBaseURL(raw string) (*url.URL, bool, error) {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return nil, false, nil
	}
	if len(trimmed) > 2048 || hasCLIControlChars(trimmed) {
		return nil, false, errors.New("invalid --server-url: contains control characters or exceeds 2048 bytes")
	}
	u, err := url.Parse(trimmed)
	if err != nil {
		return nil, false, fmt.Errorf("invalid --server-url: %w", err)
	}
	if u.User != nil {
		return nil, false, errors.New("--server-url must not embed credentials")
	}
	host := strings.TrimSpace(u.Hostname())
	if host == "" {
		return nil, false, errors.New("--server-url requires a host")
	}
	if p := u.Port(); p != "" {
		port, perr := strconv.Atoi(p)
		if perr != nil || port < 1 || port > 65535 {
			return nil, false, fmt.Errorf("invalid --server-url port %q", p)
		}
	}
	ip, isIP := netip.ParseAddr(host)
	isLoopbackIP := isIP == nil && isStrictLoopbackIP(ip)
	isLocalhostName := strings.EqualFold(strings.TrimSuffix(host, "."), "localhost")
	scheme := strings.ToLower(u.Scheme)
	switch scheme {
	case "https":
		return u, isLoopbackIP || isLocalhostName, nil
	case "http":
		if !isLoopbackIP {
			return nil, false, fmt.Errorf("refusing insecure http --server-url host %q (use https:// for non-loopback servers)", host)
		}
		if u.Port() == "" {
			return nil, false, errors.New("http loopback --server-url requires an explicit port")
		}
		return u, true, nil
	default:
		return nil, false, fmt.Errorf("invalid --server-url scheme %q (expected https or loopback http)", u.Scheme)
	}
}

// newLocalhostLoopbackHTTPClient enforces Proxy: nil (N10) for https://localhost:...
// while verifying every resolved address is strictly loopback.
func newLocalhostLoopbackHTTPClient(timeout time.Duration) *http.Client {
	if timeout <= 0 {
		timeout = defaultHTTPTimeout
	}
	dialer := &net.Dialer{Timeout: 5 * time.Second, KeepAlive: 30 * time.Second}
	return &http.Client{
		Transport: &http.Transport{
			Proxy: nil,
			DialContext: func(ctx context.Context, network, address string) (net.Conn, error) {
				host, port, err := net.SplitHostPort(address)
				if err != nil {
					return nil, err
				}
				clean := strings.Trim(host, "[]")
				if ip, perr := netip.ParseAddr(clean); perr == nil {
					if !isStrictLoopbackIP(ip) {
						return nil, fmt.Errorf("refusing non-loopback target %q", host)
					}
					return dialer.DialContext(ctx, network, net.JoinHostPort(ip.String(), port))
				}
				addrs, lerr := net.DefaultResolver.LookupNetIP(ctx, "ip", clean)
				if lerr != nil {
					return nil, lerr
				}
				for _, a := range addrs {
					u := a.Unmap()
					if isStrictLoopbackIP(u) {
						return dialer.DialContext(ctx, network, net.JoinHostPort(u.String(), port))
					}
				}
				return nil, fmt.Errorf("refusing non-loopback resolution for %q", host)
			},
			MaxIdleConns:          4,
			IdleConnTimeout:       30 * time.Second,
			ExpectContinueTimeout: 1 * time.Second,
		},
		Timeout: timeout,
		CheckRedirect: func(*http.Request, []*http.Request) error {
			return http.ErrUseLastResponse
		},
	}
}

type serverHTTPError struct {
	StatusCode int
	Endpoint   string
	Body       string
}

func (e *serverHTTPError) Error() string {
	return fmt.Sprintf("server endpoint %s returned HTTP %d: %s", e.Endpoint, e.StatusCode, proto.RedactPreview(e.Body, 160))
}

func doServerJSONGet(
	ctx context.Context,
	serverURLFlag string,
	tokenFlag string,
	deps cliDeps,
	endpointPath string,
	query url.Values,
) ([]byte, bool, error) {
	rawURL := strings.TrimSpace(serverURLFlag)
	if rawURL == "" {
		rawURL = strings.TrimSpace(deps.getenv(envServerURL))
	}
	if rawURL == "" {
		return nil, false, nil
	}
	base, isLoopback, err := validateServerBaseURL(rawURL)
	if err != nil {
		return nil, true, err
	}
	basePath := strings.TrimRight(base.Path, "/")
	unescapedPath, uerr := url.PathUnescape(endpointPath)
	if uerr != nil {
		return nil, true, fmt.Errorf("invalid endpoint path: %w", uerr)
	}
	base.Path = basePath + unescapedPath
	if endpointPath != unescapedPath {
		base.RawPath = basePath + endpointPath
	} else {
		base.RawPath = ""
	}
	base.RawQuery = query.Encode()
	base.ForceQuery = false
	base.Fragment = ""
	base.RawFragment = ""

	var client *http.Client
	if deps.httpClient != nil {
		client = deps.httpClient
	} else if isLoopback {
		// N10 invariant: loopback (127.0.0.1, ::1, and https://localhost) strictly uses Proxy: nil.
		if _, perr := netip.ParseAddr(base.Hostname()); perr == nil {
			client = newLoopbackHTTPClient(defaultHTTPTimeout)
		} else {
			client = newLocalhostLoopbackHTTPClient(defaultHTTPTimeout)
		}
	} else {
		client = &http.Client{
			Transport: &http.Transport{
				Proxy:                 http.ProxyFromEnvironment,
				MaxIdleConns:          4,
				IdleConnTimeout:       30 * time.Second,
				ExpectContinueTimeout: 1 * time.Second,
			},
			Timeout: defaultHTTPTimeout,
			CheckRedirect: func(*http.Request, []*http.Request) error {
				return http.ErrUseLastResponse
			},
		}
	}

	req, err := http.NewRequestWithContext(ctx, http.MethodGet, base.String(), nil)
	if err != nil {
		return nil, true, err
	}
	req.Header.Set("Accept", "application/json")
	tok := strings.TrimSpace(tokenFlag)
	if tok == "" {
		tok = strings.TrimSpace(deps.getenv(envAccessToken))
	}
	if tok != "" {
		req.Header.Set("Authorization", "Bearer "+tok)
	}

	resp, err := client.Do(req)
	if err != nil {
		var uerr *url.Error
		if errors.As(err, &uerr) && uerr.Err != nil {
			return nil, true, fmt.Errorf("server request %s failed: %w", endpointPath, uerr.Err)
		}
		return nil, true, fmt.Errorf("server request %s failed: %w", endpointPath, err)
	}
	defer resp.Body.Close()

	body, err := io.ReadAll(io.LimitReader(resp.Body, maxControlRespSize+1))
	if err != nil {
		return nil, true, fmt.Errorf("read server response %s: %w", endpointPath, err)
	}
	if len(body) > maxControlRespSize {
		return nil, true, fmt.Errorf("server response %s exceeds %d bytes", endpointPath, maxControlRespSize)
	}
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		errBody := string(body)
		if tok != "" {
			// Scrub bearer token BEFORE 160-rune truncation in serverHTTPError.Error().
			errBody = strings.ReplaceAll(errBody, tok, "[REDACTED]")
		}
		return nil, true, &serverHTTPError{
			StatusCode: resp.StatusCode,
			Endpoint:   endpointPath,
			Body:       errBody,
		}
	}
	return body, true, nil
}

func resolveServerToken(flagTok string, deps cliDeps) string {
	if t := strings.TrimSpace(flagTok); t != "" {
		return t
	}
	return strings.TrimSpace(deps.getenv(envAccessToken))
}

func writeServerError(deps cliDeps, jsonOut bool, err error, token string) int {
	var httpErr *serverHTTPError
	if errors.As(err, &httpErr) {
		switch httpErr.StatusCode {
		case http.StatusUnauthorized, http.StatusForbidden, http.StatusPaymentRequired:
			return writeFailureSecret(deps, jsonOut, exitDenied, "server_denied", err.Error(), token)
		case http.StatusBadRequest:
			return writeFailureSecret(deps, jsonOut, exitUsage, "invalid_request", err.Error(), token)
		case http.StatusNotFound:
			return writeFailureSecret(deps, jsonOut, exitError, "not_found", err.Error(), token)
		}
	}
	return writeFailureSecret(deps, jsonOut, exitUnavailable, "server_unavailable", err.Error(), token)
}

// --- transcript <sessionId> [--since <seq>] [--limit <n>] [--json] ---

func runTranscript(ctx context.Context, args []string, g globalOpts, deps cliDeps) int {
	fs := flag.NewFlagSet("transcript", flag.ContinueOnError)
	bindCommonFlags(fs, &g)
	var sinceSeq int64
	var limit int
	fs.Int64Var(&sinceSeq, "since", 0, "return entries with seq > since")
	fs.IntVar(&limit, "limit", transport.DefaultTranscriptLimit, "maximum entries to fetch (1..500)")

	pos, err := parseSubFlags("transcript", args, fs, map[string]bool{
		"on": true, "control-url": true, "control-sock": true, "control-socket": true, "control-token": true,
		"since": true, "limit": true,
	})
	if err != nil {
		return writeFailure(deps, g.jsonOut, exitUsage, "invalid_flags", err.Error())
	}
	if len(pos) != 1 {
		return writeFailure(deps, g.jsonOut, exitUsage, "missing_session", "usage: airtty transcript <sessionId> [--since <seq>] [--limit <n>] [--json]")
	}
	sessionID := strings.TrimSpace(pos[0])
	if !isSafeCLISegment(sessionID) {
		return writeFailure(deps, g.jsonOut, exitUsage, "invalid_session", fmt.Sprintf("invalid sessionId %q", sessionID))
	}
	if sinceSeq < 0 {
		return writeFailure(deps, g.jsonOut, exitUsage, "invalid_since", "--since must be >= 0")
	}
	if limit <= 0 {
		return writeFailure(deps, g.jsonOut, exitUsage, "invalid_limit", "--limit must be between 1 and 500")
	}
	if limit > transport.MaxTranscriptEntriesPerSession {
		limit = transport.MaxTranscriptEntriesPerSession
	}

	q := url.Values{}
	q.Set("sinceSeq", strconv.FormatInt(sinceSeq, 10))
	q.Set("limit", strconv.Itoa(limit))
	endpoint := "/v1/agent/sessions/" + sessionID + "/transcript"

	raw, configured, cerr := doControlJSONRequest(ctx, g, deps, http.MethodGet, endpoint, q, nil)
	if !configured {
		return writeFailure(deps, g.jsonOut, exitUnavailable, "daemon_unavailable", "local daemon control endpoint is not configured (set AIRTTY_CONTROL_URL or AIRTTY_CONTROL_SOCKET)")
	}
	if cerr != nil {
		return writeFailureSecret(deps, g.jsonOut, exitUnavailable, "daemon_unavailable", cerr.Error(), g.controlToken)
	}
	var slice transport.TranscriptSlice
	if err := json.Unmarshal(raw, &slice); err != nil {
		return writeFailure(deps, g.jsonOut, exitError, "invalid_response", err.Error())
	}
	if slice.Entries == nil {
		slice.Entries = []transport.StructuredEntry{}
	}

	var b strings.Builder
	fmt.Fprintf(&b, "session=%s transport=%s count=%d nextSeq=%d truncated=%t\n",
		slice.SessionID, slice.Transport, len(slice.Entries), slice.NextSeq, slice.Truncated)
	for _, e := range slice.Entries {
		fmt.Fprintf(&b, "  #%d\t[%s/%s]\t%s\t%s\n", e.Seq, e.Kind, e.Status, e.Title, proto.RedactPreview(e.BodyRedacted, 120))
	}
	return writeSuccess(deps, g.jsonOut, slice, b.String())
}

// --- sandbox probe|plan|list ---

func runSandbox(ctx context.Context, args []string, g globalOpts, deps cliDeps) int {
	if len(args) == 0 {
		return writeFailure(deps, g.jsonOut, exitUsage, "missing_subcommand", "usage: airtty sandbox <probe|plan|list> [flags]")
	}
	sub := args[0]
	rest := args[1:]

	switch sub {
	case "probe":
		fs := flag.NewFlagSet("sandbox probe", flag.ContinueOnError)
		bindCommonFlags(fs, &g)
		pos, err := parseSubFlags("sandbox probe", rest, fs, map[string]bool{
			"on": true, "control-url": true, "control-sock": true, "control-socket": true, "control-token": true,
		})
		if err != nil {
			return writeFailure(deps, g.jsonOut, exitUsage, "invalid_flags", err.Error())
		}
		if len(pos) != 0 {
			return writeFailure(deps, g.jsonOut, exitUsage, "unexpected_args", "usage: airtty sandbox probe [--json]")
		}

		var backends []sandbox.BackendStatus
		if raw, configured, cerr := doControlJSONRequest(ctx, g, deps, http.MethodGet, "/v1/sandbox/backends", nil, nil); configured {
			if cerr != nil {
				return writeFailureSecret(deps, g.jsonOut, exitUnavailable, "daemon_unavailable", cerr.Error(), g.controlToken)
			}
			var out struct {
				Backends []sandbox.BackendStatus `json:"backends"`
			}
			if err := json.Unmarshal(raw, &out); err != nil {
				return writeFailure(deps, g.jsonOut, exitError, "invalid_response", err.Error())
			}
			backends = out.Backends
		} else {
			backends = sandbox.ProbeBackends(ctx, sandboxCommandRunner)
		}
		if backends == nil {
			backends = []sandbox.BackendStatus{}
		}
		var b strings.Builder
		fmt.Fprintf(&b, "backends=%d\n", len(backends))
		for _, st := range backends {
			fmt.Fprintf(&b, "  - %s\tavailable=%t\tversion=%s\treason=%s\n", st.Kind, st.Available, st.Version, st.Reason)
		}
		return writeSuccess(deps, g.jsonOut, map[string]any{"backends": backends}, b.String())

	case "plan":
		fs := flag.NewFlagSet("sandbox plan", flag.ContinueOnError)
		bindCommonFlags(fs, &g)
		var (
			backendStr   string
			wsPath       string
			image        string
			cpus         int
			memoryMiB    int
			pidsLimit    int
			readOnlyRoot bool
			networkMode  string
			failOnBlock  bool
		)
		fs.StringVar(&backendStr, "backend", string(sandbox.BackendDocker), "sandbox backend (docker|devcontainer|apple_vz)")
		fs.StringVar(&wsPath, "workspace", "", "absolute workspace directory path (defaults to cwd)")
		fs.StringVar(&image, "image", "", "container image reference")
		fs.IntVar(&cpus, "cpus", 0, "CPU limit (1..64; 0 uses default 2)")
		fs.IntVar(&memoryMiB, "memory", 0, "memory limit in MiB (256..131072; 0 uses default 4096)")
		fs.IntVar(&pidsLimit, "pids", 0, "PIDs limit (32..4096; 0 uses default 256)")
		fs.BoolVar(&readOnlyRoot, "read-only-root", false, "mount container root filesystem read-only")
		fs.StringVar(&networkMode, "network", "none", "container network mode (none|bridge)")
		fs.BoolVar(&failOnBlock, "fail-on-block", false, "exit with code 3 when sandbox plan is blocked")

		pos, err := parseSubFlags("sandbox plan", rest, fs, map[string]bool{
			"on": true, "control-url": true, "control-sock": true, "control-socket": true, "control-token": true,
			"backend": true, "workspace": true, "image": true, "cpus": true, "memory": true, "pids": true, "network": true,
		})
		if err != nil {
			return writeFailure(deps, g.jsonOut, exitUsage, "invalid_flags", err.Error())
		}
		if len(pos) != 0 {
			return writeFailure(deps, g.jsonOut, exitUsage, "unexpected_args", "usage: airtty sandbox plan [--backend docker|devcontainer|apple_vz] [--workspace <path>] [--image <img>] [--json]")
		}
		bk := sandbox.BackendKind(strings.ToLower(strings.TrimSpace(backendStr)))
		if !bk.Valid() {
			return writeFailure(deps, g.jsonOut, exitUsage, "invalid_backend", fmt.Sprintf("invalid --backend %q (allowed: docker|devcontainer|apple_vz)", backendStr))
		}
		netMode := strings.ToLower(strings.TrimSpace(networkMode))
		if netMode != "" && netMode != "none" && netMode != "bridge" {
			return writeFailure(deps, g.jsonOut, exitUsage, "invalid_network", fmt.Sprintf("invalid --network %q (allowed: none|bridge)", networkMode))
		}
		if cpus < 0 || memoryMiB < 0 || pidsLimit < 0 {
			return writeFailure(deps, g.jsonOut, exitUsage, "invalid_resource", "--cpus, --memory, and --pids must be non-negative")
		}
		if strings.TrimSpace(wsPath) == "" {
			cwd, gerr := deps.getwd()
			if gerr != nil {
				return writeFailure(deps, g.jsonOut, exitError, "workspace_error", gerr.Error())
			}
			wsPath = cwd
		}

		req := sandbox.PlanRequest{
			Backend:       bk,
			WorkspacePath: wsPath,
			Image:         image,
			CPUs:          cpus,
			MemoryMiB:     memoryMiB,
			PIDsLimit:     pidsLimit,
			ReadOnlyRoot:  readOnlyRoot,
			NetworkMode:   netMode,
		}

		var report sandbox.PlanReport
		if raw, configured, cerr := doControlJSONRequest(ctx, g, deps, http.MethodPost, "/v1/sandbox/plan", nil, req); configured {
			if cerr != nil {
				return writeFailureSecret(deps, g.jsonOut, exitUnavailable, "daemon_unavailable", cerr.Error(), g.controlToken)
			}
			if err := json.Unmarshal(raw, &report); err != nil {
				return writeFailure(deps, g.jsonOut, exitError, "invalid_response", err.Error())
			}
		} else {
			rep, perr := sandbox.Plan(req)
			if perr != nil {
				return writeFailure(deps, g.jsonOut, exitUsage, "plan_error", perr.Error())
			}
			report = rep
		}
		var b strings.Builder
		fmt.Fprintf(&b, "backend=%s allowed=%t image=%s mount=%s findings=%d\n",
			report.Backend, report.Allowed, report.Image, report.WorkspaceMount, len(report.Findings))
		for _, f := range report.Findings {
			fmt.Fprintf(&b, "  [%s] %s: %s\n", f.Severity, f.Code, f.Message)
		}
		code := writeSuccess(deps, g.jsonOut, report, b.String())
		if code == exitOK && failOnBlock && !report.Allowed {
			return exitDenied
		}
		return code

	case "list":
		fs := flag.NewFlagSet("sandbox list", flag.ContinueOnError)
		bindCommonFlags(fs, &g)
		pos, err := parseSubFlags("sandbox list", rest, fs, map[string]bool{
			"on": true, "control-url": true, "control-sock": true, "control-socket": true, "control-token": true,
		})
		if err != nil {
			return writeFailure(deps, g.jsonOut, exitUsage, "invalid_flags", err.Error())
		}
		if len(pos) != 0 {
			return writeFailure(deps, g.jsonOut, exitUsage, "unexpected_args", "usage: airtty sandbox list [--json]")
		}

		var instances []sandbox.InstanceInfo
		if raw, configured, cerr := doControlJSONRequest(ctx, g, deps, http.MethodGet, "/v1/sandbox/instances", nil, nil); configured {
			if cerr != nil {
				return writeFailureSecret(deps, g.jsonOut, exitUnavailable, "daemon_unavailable", cerr.Error(), g.controlToken)
			}
			var out struct {
				Instances []sandbox.InstanceInfo `json:"instances"`
			}
			if err := json.Unmarshal(raw, &out); err != nil {
				return writeFailure(deps, g.jsonOut, exitError, "invalid_response", err.Error())
			}
			instances = out.Instances
		} else {
			list, lerr := sandbox.ListInstances(ctx, sandboxCommandRunner)
			if lerr != nil {
				return writeFailure(deps, g.jsonOut, exitUnavailable, "sandbox_list_failed", lerr.Error())
			}
			instances = list
		}
		if instances == nil {
			instances = []sandbox.InstanceInfo{}
		}
		var b strings.Builder
		fmt.Fprintf(&b, "instances=%d\n", len(instances))
		for _, inst := range instances {
			fmt.Fprintf(&b, "  - %s\t%s\t%s\t%s\t%s\n", inst.ID, inst.Backend, inst.Name, inst.Image, inst.Status)
		}
		return writeSuccess(deps, g.jsonOut, map[string]any{"instances": instances}, b.String())

	default:
		return writeFailure(deps, g.jsonOut, exitUsage, "unknown_subcommand", fmt.Sprintf("unknown sandbox subcommand %q (expected probe|plan|list)", sub))
	}
}

// --- audit list [--team <id>] [--action <k>] [--limit <n>] [--json] ---

type cliTeamSummary struct {
	ID              string `json:"id"`
	Name            string `json:"name"`
	Slug            string `json:"slug"`
	MyRole          string `json:"myRole"`
	MemberCount     int    `json:"memberCount"`
	CreatedAtUnixMs int64  `json:"createdAtUnixMs"`
}

func runAudit(ctx context.Context, args []string, g globalOpts, deps cliDeps) int {
	if len(args) == 0 || args[0] != "list" {
		return writeFailure(deps, g.jsonOut, exitUsage, "unknown_subcommand", "usage: airtty audit list [--team <id>] [--action <k>] [--limit <n>] [--server-url <url>] [--json]")
	}
	fs := flag.NewFlagSet("audit list", flag.ContinueOnError)
	bindCommonFlags(fs, &g)
	var (
		teamID    string
		action    string
		actor     string
		beforeSeq int64
		limit     int
		serverURL string
		token     string
	)
	fs.StringVar(&teamID, "team", "", "team id (auto-selected when user belongs to exactly one team)")
	fs.StringVar(&action, "action", "", "filter audit entries by action")
	fs.StringVar(&actor, "actor", "", "filter audit entries by actor username or user id")
	fs.Int64Var(&beforeSeq, "before-seq", 0, "pagination cursor (entries before seq)")
	fs.IntVar(&limit, "limit", defaultAuditLimit, "maximum entries to fetch (1..200)")
	fs.StringVar(&serverURL, "server-url", "", "AirTTY control server base URL (or AIRTTY_SERVER_URL)")
	fs.StringVar(&token, "token", "", "AirTTY access bearer token (or AIRTTY_ACCESS_TOKEN)")

	pos, err := parseSubFlags("audit list", args[1:], fs, map[string]bool{
		"on": true, "control-url": true, "control-sock": true, "control-socket": true, "control-token": true,
		"team": true, "action": true, "actor": true, "before-seq": true, "limit": true, "server-url": true, "token": true,
	})
	if err != nil {
		return writeFailure(deps, g.jsonOut, exitUsage, "invalid_flags", err.Error())
	}
	if len(pos) != 0 {
		return writeFailure(deps, g.jsonOut, exitUsage, "unexpected_args", "usage: airtty audit list [--team <id>] [--action <k>] [--limit <n>] [--json]")
	}
	if limit <= 0 || limit > maxAuditLimit {
		return writeFailure(deps, g.jsonOut, exitUsage, "invalid_limit", fmt.Sprintf("--limit must be between 1 and %d", maxAuditLimit))
	}
	if beforeSeq < 0 {
		return writeFailure(deps, g.jsonOut, exitUsage, "invalid_before_seq", "--before-seq must be >= 0")
	}
	if hasCLIControlChars(action) || len(action) > 128 {
		return writeFailure(deps, g.jsonOut, exitUsage, "invalid_action", "invalid --action filter")
	}
	if hasCLIControlChars(actor) || len(actor) > 128 {
		return writeFailure(deps, g.jsonOut, exitUsage, "invalid_actor", "invalid --actor filter")
	}

	effectiveTok := resolveServerToken(token, deps)
	teamID = strings.TrimSpace(teamID)
	if teamID != "" && !isSafeCLISegment(teamID) {
		return writeFailure(deps, g.jsonOut, exitUsage, "invalid_team", fmt.Sprintf("invalid --team %q", teamID))
	}

	// Ensure server URL is configured before resolving default team.
	if strings.TrimSpace(serverURL) == "" && strings.TrimSpace(deps.getenv(envServerURL)) == "" {
		return writeFailure(deps, g.jsonOut, exitUnavailable, "server_unconfigured", "server API is not configured (set AIRTTY_SERVER_URL or pass --server-url)")
	}

	if teamID == "" {
		teamsRaw, _, terr := doServerJSONGet(ctx, serverURL, token, deps, "/api/v1/teams", nil)
		if terr != nil {
			return writeServerError(deps, g.jsonOut, terr, effectiveTok)
		}
		var tResp struct {
			Teams []cliTeamSummary `json:"teams"`
		}
		if err := json.Unmarshal(teamsRaw, &tResp); err != nil {
			return writeFailure(deps, g.jsonOut, exitError, "invalid_response", err.Error())
		}
		switch len(tResp.Teams) {
		case 0:
			return writeFailure(deps, g.jsonOut, exitError, "no_teams", "no teams available for current account; specify --team <id>")
		case 1:
			teamID = strings.TrimSpace(tResp.Teams[0].ID)
			if !isSafeCLISegment(teamID) {
				return writeFailure(deps, g.jsonOut, exitError, "invalid_response", "server returned invalid team id")
			}
		default:
			ids := make([]string, 0, len(tResp.Teams))
			for _, tm := range tResp.Teams {
				ids = append(ids, tm.ID)
			}
			return writeFailure(deps, g.jsonOut, exitUsage, "missing_team", "multiple teams found; specify --team <id> (available: "+strings.Join(ids, ", ")+")")
		}
	}

	q := url.Values{}
	if a := strings.TrimSpace(action); a != "" {
		q.Set("action", a)
	}
	if ac := strings.TrimSpace(actor); ac != "" {
		q.Set("actor", ac)
	}
	if beforeSeq > 0 {
		q.Set("beforeSeq", strconv.FormatInt(beforeSeq, 10))
	}
	q.Set("limit", strconv.Itoa(limit))

	raw, _, serr := doServerJSONGet(ctx, serverURL, token, deps, "/api/v1/teams/"+url.PathEscape(teamID)+"/audit", q)
	if serr != nil {
		return writeServerError(deps, g.jsonOut, serr, effectiveTok)
	}

	var out struct {
		Entries       []map[string]any `json:"entries"`
		NextBeforeSeq int64            `json:"nextBeforeSeq"`
	}
	dec := json.NewDecoder(bytes.NewReader(raw))
	dec.UseNumber()
	if err := dec.Decode(&out); err != nil {
		return writeFailure(deps, g.jsonOut, exitError, "invalid_response", err.Error())
	}
	if out.Entries == nil {
		out.Entries = []map[string]any{}
	}
	payload := map[string]any{
		"teamId":        teamID,
		"count":         len(out.Entries),
		"nextBeforeSeq": out.NextBeforeSeq,
		"entries":       out.Entries,
	}
	var b strings.Builder
	fmt.Fprintf(&b, "team=%s entries=%d nextBeforeSeq=%d\n", teamID, len(out.Entries), out.NextBeforeSeq)
	for _, e := range out.Entries {
		summary, _ := e["summaryRedacted"].(string)
		fmt.Fprintf(&b, "  #%v\t%v\t%v\t%s\n", e["seq"], e["action"], e["actorUsername"], proto.RedactPreview(summary, 120))
	}
	return writeSuccess(deps, g.jsonOut, payload, b.String())
}

// --- team status [--team <id>] [--server-url <url>] [--json] ---

func runTeam(ctx context.Context, args []string, g globalOpts, deps cliDeps) int {
	if len(args) == 0 || args[0] != "status" {
		return writeFailure(deps, g.jsonOut, exitUsage, "unknown_subcommand", "usage: airtty team status [--team <id>] [--server-url <url>] [--json]")
	}
	fs := flag.NewFlagSet("team status", flag.ContinueOnError)
	bindCommonFlags(fs, &g)
	var teamID, serverURL, token string
	fs.StringVar(&teamID, "team", "", "optional team id to include connector and audit-chain status")
	fs.StringVar(&serverURL, "server-url", "", "AirTTY control server base URL (or AIRTTY_SERVER_URL)")
	fs.StringVar(&token, "token", "", "AirTTY access bearer token (or AIRTTY_ACCESS_TOKEN)")

	pos, err := parseSubFlags("team status", args[1:], fs, map[string]bool{
		"on": true, "control-url": true, "control-sock": true, "control-socket": true, "control-token": true,
		"team": true, "server-url": true, "token": true,
	})
	if err != nil {
		return writeFailure(deps, g.jsonOut, exitUsage, "invalid_flags", err.Error())
	}
	if len(pos) != 0 {
		return writeFailure(deps, g.jsonOut, exitUsage, "unexpected_args", "usage: airtty team status [--team <id>] [--json]")
	}
	teamID = strings.TrimSpace(teamID)
	if teamID != "" && !isSafeCLISegment(teamID) {
		return writeFailure(deps, g.jsonOut, exitUsage, "invalid_team", fmt.Sprintf("invalid --team %q", teamID))
	}

	effectiveTok := resolveServerToken(token, deps)
	rawTeams, configured, terr := doServerJSONGet(ctx, serverURL, token, deps, "/api/v1/teams", nil)
	if !configured {
		return writeFailure(deps, g.jsonOut, exitUnavailable, "server_unconfigured", "server API is not configured (set AIRTTY_SERVER_URL or pass --server-url)")
	}
	if terr != nil {
		return writeServerError(deps, g.jsonOut, terr, effectiveTok)
	}
	var teamsResp struct {
		Teams []cliTeamSummary `json:"teams"`
	}
	if err := json.Unmarshal(rawTeams, &teamsResp); err != nil {
		return writeFailure(deps, g.jsonOut, exitError, "invalid_response", err.Error())
	}
	if teamsResp.Teams == nil {
		teamsResp.Teams = []cliTeamSummary{}
	}

	relays := []map[string]any{}
	if rawRelays, _, rerr := doServerJSONGet(ctx, serverURL, token, deps, "/api/v1/relays/recommended", nil); rerr == nil {
		var rr struct {
			Relays []map[string]any `json:"relays"`
		}
		if json.Unmarshal(rawRelays, &rr) == nil && rr.Relays != nil {
			relays = rr.Relays
		}
	}

	payload := map[string]any{
		"teamCount":  len(teamsResp.Teams),
		"teams":      teamsResp.Teams,
		"relayCount": len(relays),
		"relays":     relays,
	}

	if teamID != "" {
		escTeamID := url.PathEscape(teamID)
		if rawConn, _, cerr := doServerJSONGet(ctx, serverURL, token, deps, "/api/v1/teams/"+escTeamID+"/connectors", nil); cerr == nil {
			var cr struct {
				Connectors []map[string]any `json:"connectors"`
			}
			if json.Unmarshal(rawConn, &cr) == nil {
				if cr.Connectors == nil {
					cr.Connectors = []map[string]any{}
				}
				payload["connectors"] = cr.Connectors
			}
		} else {
			return writeServerError(deps, g.jsonOut, cerr, effectiveTok)
		}
		if rawVer, _, verr := doServerJSONGet(ctx, serverURL, token, deps, "/api/v1/teams/"+escTeamID+"/audit/verify", nil); verr == nil {
			var vr map[string]any
			if json.Unmarshal(rawVer, &vr) == nil {
				payload["auditVerify"] = vr
			}
		} else {
			return writeServerError(deps, g.jsonOut, verr, effectiveTok)
		}
	}

	var b strings.Builder
	fmt.Fprintf(&b, "teams=%d relays=%d\n", len(teamsResp.Teams), len(relays))
	for _, tm := range teamsResp.Teams {
		fmt.Fprintf(&b, "  - %s\tslug=%s\trole=%s\tmembers=%d\n", tm.ID, tm.Slug, tm.MyRole, tm.MemberCount)
	}
	return writeSuccess(deps, g.jsonOut, payload, b.String())
}
