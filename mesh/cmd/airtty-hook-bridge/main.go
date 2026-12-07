package main

import (
	"bytes"
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/netip"
	"net/url"
	"os"
	"strings"
	"time"

	"sshmon/mesh/agent"
	"sshmon/mesh/proto"
)

const (
	defaultTokenEnv   = "AIRTTY_HOOK_TOKEN"
	defaultTimeout    = 5 * time.Minute
	maxStdinBytes     = 256 * 1024
	maxResponseBytes  = 256 * 1024
	exitCodeAllow     = 0
	exitCodeEventErr  = 1
	exitCodeDenyBlock = 2
)

type bridgeDeps struct {
	stdin    io.Reader
	stdout   io.Writer
	stderr   io.Writer
	getenv   func(string) string
	client   *http.Client
	now      func() time.Time
	registry *agent.Registry
}

type bridgeDecisionOutput struct {
	Decision     string               `json:"decision"`
	Allow        bool                 `json:"allow"`
	ApprovalID   string               `json:"approvalId,omitempty"`
	Status       proto.ApprovalStatus `json:"status,omitempty"`
	Source       proto.DecisionSource `json:"source"`
	PolicyTier   proto.PolicyTier     `json:"policyTier,omitempty"`
	PolicyRuleID string               `json:"policyRuleId,omitempty"`
	Reason       string               `json:"reason,omitempty"`
}

type approvalStdinPayload struct {
	ApprovalID    string `json:"approvalId"`
	WorkspaceID   string `json:"workspaceId"`
	WorkspaceRoot string `json:"workspaceRoot"`
	NodeID        string `json:"nodeId"`
	ToolName      string `json:"toolName"`
	ActionKind    string `json:"actionKind"`
	Command       string `json:"command"`
	TargetPath    string `json:"targetPath"`
	TimeoutSec    int    `json:"timeoutSec"`
	TimeoutMs     int64  `json:"timeoutMs"`
}

type eventStdinPayload struct {
	EventID          string                `json:"eventId"`
	WorkspaceID      string                `json:"workspaceId"`
	NodeID           string                `json:"nodeId"`
	Seq              int64                 `json:"seq"`
	Source           proto.IntegrationTier `json:"source"`
	TurnState        proto.TurnState       `json:"turnState"`
	Summary          string                `json:"summary"`
	SummaryRedacted  string                `json:"summaryRedacted"`
	OccurredAtUnixMs int64                 `json:"occurredAtUnixMs"`
}

// newLoopbackTransport constructs an http.Transport dedicated to talking to
// the local AirTTY broker on 127.0.0.1 / ::1.
//
// N10 HARD INVARIANT: Proxy is explicitly nil (never http.ProxyFromEnvironment)
// so loopback approval callbacks are never hijacked by host proxies, while
// leaving HTTP_PROXY / HTTPS_PROXY environment variables strictly untouched.
// DialContext also verifies every resolved IP is strictly loopback (prevents
// DNS or /etc/hosts rebinding of "localhost" to a non-loopback address).
func newLoopbackTransport() *http.Transport {
	dialer := &net.Dialer{
		Timeout:   5 * time.Second,
		KeepAlive: 30 * time.Second,
	}
	return &http.Transport{
		Proxy:                 nil,
		DialContext:           loopbackOnlyDialContext(dialer, net.DefaultResolver.LookupNetIP),
		ForceAttemptHTTP2:     false,
		MaxIdleConns:          4,
		IdleConnTimeout:       30 * time.Second,
		ResponseHeaderTimeout: 0, // governed per-request by context timeout
		ExpectContinueTimeout: 1 * time.Second,
	}
}

type ipLookupFunc func(ctx context.Context, network, host string) ([]netip.Addr, error)

func loopbackOnlyDialContext(dialer *net.Dialer, lookup ipLookupFunc) func(ctx context.Context, network, address string) (net.Conn, error) {
	return func(ctx context.Context, network, address string) (net.Conn, error) {
		host, port, err := net.SplitHostPort(address)
		if err != nil {
			return nil, fmt.Errorf("invalid dial address %q: %w", address, err)
		}
		if addr, parseErr := netip.ParseAddr(host); parseErr == nil {
			if !addr.Unmap().IsLoopback() {
				return nil, fmt.Errorf("refusing non-loopback dial target %q", host)
			}
			return dialer.DialContext(ctx, network, net.JoinHostPort(addr.String(), port))
		}
		ips, err := lookup(ctx, "ip", host)
		if err != nil {
			return nil, fmt.Errorf("resolve loopback host %q: %w", host, err)
		}
		if len(ips) == 0 {
			return nil, fmt.Errorf("no IP addresses resolved for %q", host)
		}
		var lastErr error
		for _, ip := range ips {
			if !ip.Unmap().IsLoopback() {
				return nil, fmt.Errorf("host %q resolved to non-loopback address %s", host, ip)
			}
		}
		for _, ip := range ips {
			conn, dialErr := dialer.DialContext(ctx, network, net.JoinHostPort(ip.String(), port))
			if dialErr == nil {
				return conn, nil
			}
			lastErr = dialErr
		}
		return nil, lastErr
	}
}

func newLoopbackHTTPClient(timeout time.Duration) *http.Client {
	return &http.Client{
		Transport: newLoopbackTransport(),
		Timeout:   timeout,
		CheckRedirect: func(*http.Request, []*http.Request) error {
			return http.ErrUseLastResponse
		},
	}
}

func main() {
	code := run(context.Background(), os.Args[1:], bridgeDeps{
		stdin:  os.Stdin,
		stdout: os.Stdout,
		stderr: os.Stderr,
		getenv: os.Getenv,
		now:    time.Now,
	})
	os.Exit(code)
}

func run(ctx context.Context, args []string, deps bridgeDeps) int {
	if deps.stdin == nil {
		deps.stdin = bytes.NewReader(nil)
	}
	if deps.stdout == nil {
		deps.stdout = io.Discard
	}
	if deps.stderr == nil {
		deps.stderr = io.Discard
	}
	if deps.getenv == nil {
		deps.getenv = os.Getenv
	}
	if deps.now == nil {
		deps.now = time.Now
	}

	fs := flag.NewFlagSet("airtty-hook-bridge", flag.ContinueOnError)
	fs.SetOutput(deps.stderr)

	var (
		endpoint      string
		tokenEnv      string
		sessionID     string
		workspaceID   string
		workspaceRoot string
		cliName       string
		adapterName   string
		eventName     string
		timeout       time.Duration
	)
	fs.StringVar(&endpoint, "endpoint", "", "loopback AirTTY broker base URL (e.g. http://127.0.0.1:41900)")
	fs.StringVar(&tokenEnv, "token-env", defaultTokenEnv, "environment variable containing bearer hook token")
	fs.StringVar(&sessionID, "session-id", "", "AirTTY session identifier (defaults to AIRTTY_SESSION_ID)")
	fs.StringVar(&workspaceID, "workspace-id", "", "optional AirTTY workspace identifier (defaults to AIRTTY_WORKSPACE_ID)")
	fs.StringVar(&workspaceRoot, "workspace-root", "", "optional workspace root path (defaults to AIRTTY_WORKSPACE_ROOT)")
	fs.StringVar(&cliName, "cli", "other", "agent kind (claude|codex|gemini|agy|opencode|other)")
	fs.StringVar(&adapterName, "adapter", "", "official CLI hook adapter dispatch (claude|codex|gemini|agy)")
	fs.StringVar(&eventName, "event", "", "canonical protocol event kind or adapter hook event (e.g. approval.requested, turn.completed)")
	fs.DurationVar(&timeout, "timeout", defaultTimeout, "request timeout (e.g. 5m, 30s)")

	rawEventArg := extractRawFlagArg(args, "event")
	rawAdapterArg := extractRawFlagArg(args, "adapter")
	if err := fs.Parse(args); err != nil {
		rawEv := firstNonEmpty(eventName, rawEventArg)
		if shouldFailClosedForEvent(rawEv) {
			adp := lookupOptionalBridgeAdapter(deps.registry, firstNonEmpty(adapterName, rawAdapterArg))
			return writeFailClosedForAdapter(deps, adp, nil, "", rawEv, "", fmt.Sprintf("flag parse error: %v", err))
		}
		return exitCodeEventErr
	}

	explicitAdapter := strings.ToLower(strings.TrimSpace(adapterName))
	var activeAdapter agent.AgentAdapter
	failClosed := shouldFailClosedForEvent(eventName)
	token := ""
	fail := func(msg string) int {
		safe := sanitizeBridgeMessage(msg, token)
		if failClosed {
			return writeFailClosedForAdapter(deps, activeAdapter, nil, "", eventName, token, safe)
		}
		fmt.Fprintf(deps.stderr, "airtty-hook-bridge: %s\n", safe)
		return exitCodeEventErr
	}

	if explicitAdapter != "" {
		if !isHookBridgeAdapter(explicitAdapter) {
			failClosed = true
			return fail(fmt.Sprintf("unsupported --adapter %q (expected claude|codex|gemini|agy)", adapterName))
		}
		adp, rerr := resolveBridgeAdapter(deps.registry, explicitAdapter)
		if rerr != nil {
			failClosed = true
			return fail(fmt.Sprintf("load adapter %q: %v", explicitAdapter, rerr))
		}
		activeAdapter = adp
		cliSet := flagWasSet(fs, "cli")
		normCLI := strings.ToLower(strings.TrimSpace(cliName))
		if cliSet && normCLI != "" && normCLI != explicitAdapter {
			return fail(fmt.Sprintf("--cli %q conflicts with --adapter %q", cliName, explicitAdapter))
		}
		cliName = explicitAdapter
	}

	if strings.TrimSpace(tokenEnv) == "" {
		tokenEnv = defaultTokenEnv
	}
	token = strings.TrimSpace(deps.getenv(tokenEnv))

	if explicitAdapter == "" {
		kind := proto.AgentEventKind(strings.TrimSpace(eventName))
		if !kind.Valid() {
			return fail(fmt.Sprintf("invalid or missing --event %q", eventName))
		}
	} else {
		if _, _, perr := parseAdapterEvent(eventName, nil); perr != nil {
			failClosed = true
			return fail(perr.Error())
		}
	}

	baseURL, err := validateLoopbackEndpoint(endpoint)
	if err != nil {
		return fail(err.Error())
	}
	if timeout <= 0 {
		return fail(fmt.Sprintf("timeout must be positive, got %s", timeout))
	}
	if strings.TrimSpace(sessionID) == "" {
		sessionID = strings.TrimSpace(deps.getenv("AIRTTY_SESSION_ID"))
	}
	if strings.TrimSpace(workspaceID) == "" {
		workspaceID = strings.TrimSpace(deps.getenv("AIRTTY_WORKSPACE_ID"))
	}
	if strings.TrimSpace(workspaceRoot) == "" {
		workspaceRoot = strings.TrimSpace(deps.getenv("AIRTTY_WORKSPACE_ROOT"))
	}
	agentKind := proto.AgentKind(strings.ToLower(strings.TrimSpace(cliName)))
	kind := proto.AgentEventKind(strings.TrimSpace(eventName))
	blocking := kind == proto.EventApprovalRequested
	if !agentKind.Valid() || ((blocking || explicitAdapter != "") && agentKind == proto.AgentKindNone) {
		return fail(fmt.Sprintf("invalid --cli %q", cliName))
	}
	if token == "" {
		return fail(fmt.Sprintf("bearer token env %q is empty", tokenEnv))
	}

	rawStdin, err := readBounded(deps.stdin, maxStdinBytes)
	if err != nil {
		return fail(fmt.Sprintf("read stdin: %v", err))
	}

	// Auto-route real vendor hook payloads emitted via adapter hook configs
	// (`--cli claude|codex|gemini|agy`) while preserving generic JSON payloads.
	if activeAdapter == nil && isHookBridgeAdapter(string(agentKind)) && looksLikeVendorHookPayload(rawStdin) {
		adp, rerr := resolveBridgeAdapter(deps.registry, string(agentKind))
		if rerr != nil {
			return fail(fmt.Sprintf("load adapter %q: %v", agentKind, rerr))
		}
		activeAdapter = adp
	}

	client := deps.client
	if client == nil {
		client = newLoopbackHTTPClient(timeout)
	}

	reqCtx, cancel := context.WithTimeout(ctx, timeout)
	defer cancel()

	if activeAdapter != nil {
		return handleAdapterDispatch(reqCtx, client, activeAdapter, baseURL, token, sessionID, workspaceID, workspaceRoot, eventName, timeout, rawStdin, deps)
	}

	if sessionID == "" {
		return fail("--session-id is required")
	}

	if blocking {
		return handleBlockingApproval(reqCtx, client, baseURL, token, sessionID, workspaceID, workspaceRoot, agentKind, timeout, rawStdin, deps)
	}
	return handleEvent(reqCtx, client, baseURL, token, sessionID, workspaceID, agentKind, kind, rawStdin, deps)
}

func handleBlockingApproval(
	ctx context.Context,
	client *http.Client,
	baseURL, token, sessionID, workspaceID, workspaceRoot string,
	agentKind proto.AgentKind,
	timeout time.Duration,
	rawStdin []byte,
	deps bridgeDeps,
) int {
	trimmed := bytes.TrimSpace(rawStdin)
	if len(trimmed) == 0 {
		return writeFailClosedDeny(deps, "", "empty approval payload on stdin")
	}
	var payload approvalStdinPayload
	if err := json.Unmarshal(trimmed, &payload); err != nil {
		return writeFailClosedDeny(deps, "", fmt.Sprintf("malformed approval payload: %v", err))
	}
	if strings.TrimSpace(payload.ToolName) == "" {
		return writeFailClosedDeny(deps, payload.ApprovalID, "missing toolName in approval payload")
	}
	if payload.WorkspaceID == "" {
		payload.WorkspaceID = workspaceID
	}
	if payload.WorkspaceRoot == "" {
		payload.WorkspaceRoot = workspaceRoot
	}
	timeoutMs := payload.TimeoutMs
	timeoutSec := payload.TimeoutSec
	if timeoutMs <= 0 && timeoutSec <= 0 {
		timeoutMs = timeout.Milliseconds()
	}

	waitReq := agent.ApprovalWaitRequest{
		ApprovalID:    strings.TrimSpace(payload.ApprovalID),
		SessionID:     sessionID,
		WorkspaceID:   strings.TrimSpace(payload.WorkspaceID),
		WorkspaceRoot: strings.TrimSpace(payload.WorkspaceRoot),
		NodeID:        strings.TrimSpace(payload.NodeID),
		AgentKind:     agentKind,
		Source:        proto.IntegrationAdapterL1,
		ToolName:      strings.TrimSpace(payload.ToolName),
		ActionKind:    strings.TrimSpace(payload.ActionKind),
		Command:       payload.Command,
		TargetPath:    payload.TargetPath,
		TimeoutSec:    timeoutSec,
		TimeoutMs:     timeoutMs,
	}

	status, respBody, err := postJSON(ctx, client, baseURL+"/v1/approvals/wait", token, waitReq)
	if err != nil {
		return writeFailClosedDeny(deps, waitReq.ApprovalID, sanitizeBridgeMessage(fmt.Sprintf("broker request failed: %v", err), token))
	}
	if status < 200 || status >= 300 {
		return writeFailClosedDeny(deps, waitReq.ApprovalID, fmt.Sprintf("broker returned HTTP %d", status))
	}

	var waitResp agent.ApprovalWaitResponse
	if err := json.Unmarshal(respBody, &waitResp); err != nil {
		return writeFailClosedDeny(deps, waitReq.ApprovalID, fmt.Sprintf("malformed broker response: %v", err))
	}
	if err := waitResp.Envelope.Validate(); err != nil {
		return writeFailClosedDeny(deps, waitReq.ApprovalID, fmt.Sprintf("invalid broker envelope: %v", err))
	}
	if err := waitResp.Decision.Validate(); err != nil {
		return writeFailClosedDeny(deps, waitReq.ApprovalID, fmt.Sprintf("invalid broker decision: %v", err))
	}
	if waitResp.Decision.ApprovalID != waitResp.Envelope.ApprovalID {
		return writeFailClosedDeny(deps, waitReq.ApprovalID, "broker response approvalId mismatch between envelope and decision")
	}
	if waitReq.ApprovalID != "" && waitResp.Envelope.ApprovalID != waitReq.ApprovalID {
		return writeFailClosedDeny(deps, waitReq.ApprovalID, "broker response approvalId does not match requested approvalId")
	}

	if waitResp.Decision.Allow &&
		(waitResp.Envelope.Status == proto.ApprovalApproved || waitResp.Envelope.Status == proto.ApprovalAutoApproved) {
		out := bridgeDecisionOutput{
			Decision:     "allow",
			Allow:        true,
			ApprovalID:   waitResp.Envelope.ApprovalID,
			Status:       waitResp.Envelope.Status,
			Source:       waitResp.Decision.Source,
			PolicyTier:   waitResp.Envelope.PolicyTier,
			PolicyRuleID: waitResp.Envelope.PolicyRuleID,
			Reason:       waitResp.Decision.Reason,
		}
		writeSingleLineJSON(deps.stdout, out)
		return exitCodeAllow
	}

	out := bridgeDecisionOutput{
		Decision:     "deny",
		Allow:        false,
		ApprovalID:   waitResp.Envelope.ApprovalID,
		Status:       waitResp.Envelope.Status,
		Source:       waitResp.Decision.Source,
		PolicyTier:   waitResp.Envelope.PolicyTier,
		PolicyRuleID: waitResp.Envelope.PolicyRuleID,
		Reason:       firstNonEmpty(waitResp.Decision.Reason, "denied by policy or user"),
	}
	writeSingleLineJSON(deps.stdout, out)
	return exitCodeDenyBlock
}

func handleEvent(
	ctx context.Context,
	client *http.Client,
	baseURL, token, sessionID, workspaceID string,
	agentKind proto.AgentKind,
	kind proto.AgentEventKind,
	rawStdin []byte,
	deps bridgeDeps,
) int {
	var payload eventStdinPayload
	if trimmed := bytes.TrimSpace(rawStdin); len(trimmed) > 0 {
		if err := json.Unmarshal(trimmed, &payload); err != nil {
			fmt.Fprintf(deps.stderr, "airtty-hook-bridge: malformed event payload: %v\n", err)
			return exitCodeEventErr
		}
	}
	if payload.EventID == "" {
		payload.EventID = newEventID(deps.now())
	}
	if payload.WorkspaceID == "" {
		payload.WorkspaceID = workspaceID
	}
	if payload.Source == "" {
		payload.Source = proto.IntegrationAdapterL1
	}
	if payload.TurnState == "" {
		payload.TurnState = defaultTurnStateForEvent(kind)
	}
	if payload.OccurredAtUnixMs <= 0 {
		payload.OccurredAtUnixMs = deps.now().UnixMilli()
	}
	rawSummary := payload.SummaryRedacted
	if rawSummary == "" {
		rawSummary = payload.Summary
	}

	ev := proto.AgentEvent{
		EventID:          strings.TrimSpace(payload.EventID),
		SessionID:        sessionID,
		WorkspaceID:      strings.TrimSpace(payload.WorkspaceID),
		NodeID:           strings.TrimSpace(payload.NodeID),
		Seq:              payload.Seq,
		Kind:             kind,
		AgentKind:        agentKind,
		Source:           payload.Source,
		TurnState:        payload.TurnState,
		SummaryRedacted:  proto.RedactPreview(rawSummary, proto.DefaultMaxSummaryRunes),
		OccurredAtUnixMs: payload.OccurredAtUnixMs,
	}
	if err := ev.Validate(); err != nil {
		fmt.Fprintf(deps.stderr, "airtty-hook-bridge: invalid event: %v\n", err)
		return exitCodeEventErr
	}

	status, respBody, err := postJSON(ctx, client, baseURL+"/v1/events", token, ev)
	if err != nil {
		fmt.Fprintf(deps.stderr, "airtty-hook-bridge: %s\n", sanitizeBridgeMessage(fmt.Sprintf("broker event post failed: %v", err), token))
		return exitCodeEventErr
	}
	if status < 200 || status >= 300 {
		fmt.Fprintf(deps.stderr, "airtty-hook-bridge: broker returned HTTP %d\n", status)
		return exitCodeEventErr
	}
	var ack agent.EventIngestResponse
	if err := json.Unmarshal(respBody, &ack); err != nil {
		fmt.Fprintf(deps.stderr, "airtty-hook-bridge: malformed broker event ack: %v\n", err)
		return exitCodeEventErr
	}
	writeSingleLineJSON(deps.stdout, ack)
	return exitCodeAllow
}

func postJSON(ctx context.Context, client *http.Client, targetURL, token string, body any) (int, []byte, error) {
	encoded, err := json.Marshal(body)
	if err != nil {
		return 0, nil, err
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, targetURL, bytes.NewReader(encoded))
	if err != nil {
		return 0, nil, err
	}
	req.Header.Set("Content-Type", "application/json; charset=utf-8")
	req.Header.Set("Authorization", "Bearer "+token)

	resp, err := client.Do(req)
	if err != nil {
		var uerr *url.Error
		if errors.As(err, &uerr) && uerr.Err != nil {
			return 0, nil, fmt.Errorf("http %s failed: %w", strings.ToLower(strings.TrimSpace(uerr.Op)), uerr.Err)
		}
		return 0, nil, err
	}
	defer resp.Body.Close()

	respBytes, err := readBounded(resp.Body, maxResponseBytes)
	if err != nil {
		return resp.StatusCode, nil, err
	}
	return resp.StatusCode, respBytes, nil
}

func validateLoopbackEndpoint(raw string) (string, error) {
	s := strings.TrimSpace(raw)
	if s == "" {
		return "", errors.New("--endpoint is required")
	}
	u, err := url.Parse(s)
	if err != nil {
		return "", errors.New("invalid --endpoint URL")
	}
	if u.Scheme != "http" && u.Scheme != "https" {
		return "", fmt.Errorf("--endpoint scheme must be http or https, got %q", u.Scheme)
	}
	if u.User != nil {
		return "", errors.New("--endpoint must not contain userinfo credentials")
	}
	if u.RawQuery != "" || u.Fragment != "" {
		return "", errors.New("--endpoint must not contain query or fragment components")
	}
	host := u.Hostname()
	if host == "" {
		return "", errors.New("--endpoint host is required")
	}
	if !strings.EqualFold(host, "localhost") {
		addr, parseErr := netip.ParseAddr(host)
		if parseErr != nil || !addr.Unmap().IsLoopback() {
			return "", errors.New("--endpoint must target loopback (127.0.0.1, ::1, or localhost)")
		}
	}
	return strings.TrimRight(u.String(), "/"), nil
}

func readBounded(r io.Reader, limit int64) ([]byte, error) {
	data, err := io.ReadAll(io.LimitReader(r, limit+1))
	if err != nil {
		return nil, err
	}
	if int64(len(data)) > limit {
		return nil, fmt.Errorf("payload exceeds %d byte limit", limit)
	}
	return data, nil
}

func writeFailClosedDeny(deps bridgeDeps, approvalID, reason string) int {
	safeReason := sanitizeBridgeMessage(reason, "")
	fmt.Fprintf(deps.stderr, "airtty-hook-bridge: fail-closed deny: %s\n", safeReason)
	out := bridgeDecisionOutput{
		Decision:   "deny",
		Allow:      false,
		ApprovalID: approvalID,
		Status:     proto.ApprovalDenied,
		Source:     proto.DecisionTimeoutDeny,
		Reason:     safeReason,
	}
	writeSingleLineJSON(deps.stdout, out)
	return exitCodeDenyBlock
}

func writeSingleLineJSON(w io.Writer, payload any) {
	data, err := json.Marshal(payload)
	if err != nil {
		return
	}
	_, _ = w.Write(append(data, '\n'))
}

func defaultTurnStateForEvent(kind proto.AgentEventKind) proto.TurnState {
	switch kind {
	case proto.EventSessionStarted:
		return proto.TurnStateIdle
	case proto.EventTurnWorking:
		return proto.TurnStateThinking
	case proto.EventApprovalRequested:
		return proto.TurnStateWaitingApproval
	case proto.EventApprovalResolved:
		return proto.TurnStateThinking
	case proto.EventTurnCompleted:
		return proto.TurnStateTurnDone
	case proto.EventTurnFailed:
		return proto.TurnStateError
	default:
		return proto.TurnStateNone
	}
}

// shouldFailClosedForEvent returns true for approval.requested (and blocking
// vendor hook event names) AND for missing, ambiguous, or unknown event names
// so flag parse errors or typos fail closed with exit 2 + deny JSON. Only
// explicitly recognized non-blocking events return exit 1 on failure.
func shouldFailClosedForEvent(name string) bool {
	trimmed := strings.TrimSpace(name)
	kind := proto.AgentEventKind(trimmed)
	switch kind {
	case proto.EventSessionStarted,
		proto.EventTurnWorking,
		proto.EventApprovalResolved,
		proto.EventTurnCompleted,
		proto.EventTurnFailed:
		return false
	}
	switch trimmed {
	case "SessionStart", "session_start",
		"PostToolUse", "AfterTool", "tool_after",
		"PostToolUseFailure", "Interrupt", "error",
		"Stop", "AfterAgent", "SessionEnd", "turn_stop",
		"UserPromptSubmit", "BeforeAgent", "PreInvocation", "PostInvocation", "turn_start",
		"Notification", "notification",
		"tool_before":
		return false
	default:
		return true
	}
}

func extractRawFlagArg(args []string, name string) string {
	longFlag := "--" + name
	shortFlag := "-" + name
	longEq := longFlag + "="
	shortEq := shortFlag + "="
	for i := 0; i < len(args); i++ {
		a := args[i]
		if a == "--" {
			break
		}
		if a == longFlag || a == shortFlag {
			if i+1 < len(args) {
				return args[i+1]
			}
			return ""
		}
		if strings.HasPrefix(a, longEq) {
			return strings.TrimPrefix(a, longEq)
		}
		if strings.HasPrefix(a, shortEq) {
			return strings.TrimPrefix(a, shortEq)
		}
	}
	return ""
}

func newEventID(now time.Time) string {
	var buf [8]byte
	if _, err := rand.Read(buf[:]); err == nil {
		return "hb-" + hex.EncodeToString(buf[:])
	}
	return fmt.Sprintf("hb-%d", now.UnixNano())
}

func firstNonEmpty(a, b string) string {
	if strings.TrimSpace(a) != "" {
		return a
	}
	return b
}
