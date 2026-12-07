package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"net/http"
	"strings"
	"time"

	"sshmon/mesh/agent"
	"sshmon/mesh/agent/adapters"
	"sshmon/mesh/proto"
)

func isHookBridgeAdapter(name string) bool {
	switch strings.ToLower(strings.TrimSpace(name)) {
	case "claude", "codex", "gemini", "agy":
		return true
	default:
		return false
	}
}

func resolveBridgeAdapter(reg *agent.Registry, name string) (agent.AgentAdapter, error) {
	norm := strings.ToLower(strings.TrimSpace(name))
	if !isHookBridgeAdapter(norm) {
		return nil, fmt.Errorf("unsupported hook bridge adapter %q", name)
	}
	if reg == nil {
		var err error
		reg, err = adapters.NewDefaultRegistry()
		if err != nil {
			return nil, err
		}
	}
	adp, ok := reg.Get(norm)
	if !ok || adp == nil {
		return nil, fmt.Errorf("adapter %q is not registered", norm)
	}
	return adp, nil
}

func lookupOptionalBridgeAdapter(reg *agent.Registry, name string) agent.AgentAdapter {
	if !isHookBridgeAdapter(name) {
		return nil
	}
	adp, err := resolveBridgeAdapter(reg, name)
	if err != nil {
		return nil
	}
	return adp
}

func flagWasSet(fs *flag.FlagSet, name string) bool {
	found := false
	fs.Visit(func(f *flag.Flag) {
		if f.Name == name {
			found = true
		}
	})
	return found
}

type hookEventPeek struct {
	HookEventSnake string `json:"hook_event_name"`
	HookEventCamel string `json:"hookEventName"`
	ToolNameCamel  string `json:"toolName"`
}

func peekHookEventName(raw []byte) string {
	trimmed := bytes.TrimSpace(raw)
	if len(trimmed) == 0 || trimmed[0] != '{' {
		return ""
	}
	var p hookEventPeek
	if err := json.Unmarshal(trimmed, &p); err != nil {
		return ""
	}
	if s := strings.TrimSpace(p.HookEventSnake); s != "" {
		return s
	}
	return strings.TrimSpace(p.HookEventCamel)
}

func looksLikeVendorHookPayload(raw []byte) bool {
	trimmed := bytes.TrimSpace(raw)
	if len(trimmed) == 0 || trimmed[0] != '{' {
		return false
	}
	var p hookEventPeek
	if err := json.Unmarshal(trimmed, &p); err != nil {
		return false
	}
	if strings.TrimSpace(p.ToolNameCamel) != "" {
		return false
	}
	return strings.TrimSpace(p.HookEventSnake) != "" || strings.TrimSpace(p.HookEventCamel) != ""
}

func parseAdapterEvent(eventName string, rawStdin []byte) (agent.InboundKind, bool, error) {
	trimmed := strings.TrimSpace(eventName)
	hookHint := peekHookEventName(rawStdin)
	switch trimmed {
	case string(proto.EventApprovalRequested), string(agent.InboundApprovalRequest),
		"PermissionRequest", "PreToolUse", "BeforeTool":
		return agent.InboundApprovalRequest, true, nil
	case string(agent.InboundToolBefore):
		return agent.InboundToolBefore, false, nil
	case string(proto.EventSessionStarted), string(agent.InboundSessionStart), "SessionStart":
		return agent.InboundSessionStart, false, nil
	case string(proto.EventTurnCompleted), string(agent.InboundTurnStop), "Stop", "AfterAgent", "SessionEnd":
		return agent.InboundTurnStop, false, nil
	case string(proto.EventTurnFailed), string(agent.InboundError), "PostToolUseFailure", "Interrupt":
		return agent.InboundError, false, nil
	case string(agent.InboundToolAfter), "PostToolUse", "AfterTool":
		return agent.InboundToolAfter, false, nil
	case string(agent.InboundTurnStart), "UserPromptSubmit", "BeforeAgent", "PreInvocation", "PostInvocation":
		return agent.InboundTurnStart, false, nil
	case string(agent.InboundNotification), "Notification":
		return agent.InboundNotification, false, nil
	case string(proto.EventTurnWorking):
		switch hookHint {
		case "PostToolUse", "AfterTool":
			return agent.InboundToolAfter, false, nil
		case "PostToolUseFailure", "Interrupt":
			return agent.InboundError, false, nil
		case "Notification":
			return agent.InboundNotification, false, nil
		case "PreToolUse", "BeforeTool":
			return agent.InboundToolBefore, false, nil
		default:
			return agent.InboundTurnStart, false, nil
		}
	default:
		return "", true, fmt.Errorf("invalid or unsupported --event %q", eventName)
	}
}

func handleAdapterDispatch(
	ctx context.Context,
	client *http.Client,
	adp agent.AgentAdapter,
	baseURL, token, sessionID, workspaceID, workspaceRoot, eventName string,
	timeout time.Duration,
	rawStdin []byte,
	deps bridgeDeps,
) int {
	inboundKind, blocking, err := parseAdapterEvent(eventName, rawStdin)
	if err != nil {
		return writeFailClosedForAdapter(deps, adp, nil, "", token, err.Error())
	}

	ev, err := adp.TranslateInbound(rawStdin, inboundKind)
	if err != nil || ev == nil {
		msg := "adapter failed to translate inbound payload"
		if err != nil {
			msg = fmt.Sprintf("adapter translate inbound failed: %v", err)
		}
		if blocking {
			return writeFailClosedForAdapter(deps, adp, nil, "", token, msg)
		}
		fmt.Fprintf(deps.stderr, "airtty-hook-bridge: %s\n", sanitizeBridgeMessage(msg, token))
		return exitCodeEventErr
	}

	vendorSessionID := strings.TrimSpace(ev.SessionID)
	effectiveSessionID := firstNonEmpty(sessionID, vendorSessionID)
	if effectiveSessionID == "" {
		msg := "missing session identifier from --session-id and payload"
		if blocking || ev.Kind == proto.EventApprovalRequested {
			return writeFailClosedForAdapter(deps, adp, ev.Approval, "", token, msg)
		}
		fmt.Fprintf(deps.stderr, "airtty-hook-bridge: %s\n", sanitizeBridgeMessage(msg, token))
		return exitCodeEventErr
	}

	if strings.TrimSpace(ev.EventID) == "" {
		ev.EventID = newEventID(deps.now())
	}
	if strings.TrimSpace(ev.WorkspaceID) == "" {
		ev.WorkspaceID = workspaceID
	}
	if ev.Source == "" {
		ev.Source = proto.IntegrationAdapterL1
	}
	if ev.OccurredAtUnixMs <= 0 {
		ev.OccurredAtUnixMs = deps.now().UnixMilli()
	}
	ev.SummaryRedacted = proto.RedactPreview(ev.SummaryRedacted, proto.DefaultMaxSummaryRunes)

	if blocking || ev.Kind == proto.EventApprovalRequested {
		if ev.Approval == nil {
			return writeFailClosedForAdapter(deps, adp, nil, "", token, "blocking approval event missing approval envelope")
		}
		return handleAdapterBlockingApproval(
			ctx, client, adp, baseURL, token, effectiveSessionID, vendorSessionID, workspaceID, workspaceRoot, timeout, ev, deps,
		)
	}

	ev.SessionID = effectiveSessionID
	if err := ev.Validate(); err != nil {
		fmt.Fprintf(deps.stderr, "airtty-hook-bridge: %s\n", sanitizeBridgeMessage(fmt.Sprintf("invalid translated event: %v", err), token))
		return exitCodeEventErr
	}

	status, respBody, err := postJSON(ctx, client, baseURL+"/v1/events", token, *ev)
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
		fmt.Fprintf(deps.stderr, "airtty-hook-bridge: %s\n", sanitizeBridgeMessage(fmt.Sprintf("malformed broker event ack: %v", err), token))
		return exitCodeEventErr
	}
	writeSingleLineJSON(deps.stdout, ack)
	return exitCodeAllow
}

func handleAdapterBlockingApproval(
	ctx context.Context,
	client *http.Client,
	adp agent.AgentAdapter,
	baseURL, token, effectiveSessionID, vendorSessionID, workspaceID, workspaceRoot string,
	timeout time.Duration,
	ev *proto.AgentEvent,
	deps bridgeDeps,
) int {
	origEnv := *ev.Approval
	waitReq := agent.ApprovalWaitRequest{
		ApprovalID:    strings.TrimSpace(origEnv.ApprovalID),
		SessionID:     effectiveSessionID,
		WorkspaceID:   firstNonEmpty(origEnv.WorkspaceID, workspaceID),
		WorkspaceRoot: strings.TrimSpace(workspaceRoot),
		NodeID:        strings.TrimSpace(origEnv.NodeID),
		AgentKind:     ev.AgentKind,
		Source:        ev.Source,
		ToolName:      strings.TrimSpace(origEnv.ToolName),
		ActionKind:    strings.TrimSpace(origEnv.ActionKind),
		Command:       origEnv.CommandPreviewRedacted,
		TargetPath:    origEnv.TargetPath,
		TimeoutMs:     timeout.Milliseconds(),
	}

	status, respBody, err := postJSON(ctx, client, baseURL+"/v1/approvals/wait", token, waitReq)
	if err != nil {
		reason := fmt.Sprintf("broker request failed: %v", err)
		if errors.Is(err, context.DeadlineExceeded) {
			reason = "approval timed out waiting for broker; denied fail-closed"
		}
		return writeFailClosedForAdapter(deps, adp, &origEnv, origEnv.ApprovalID, token, reason)
	}
	if status < 200 || status >= 300 {
		return writeFailClosedForAdapter(deps, adp, &origEnv, origEnv.ApprovalID, token, fmt.Sprintf("broker returned HTTP %d", status))
	}

	var waitResp agent.ApprovalWaitResponse
	if err := json.Unmarshal(respBody, &waitResp); err != nil {
		return writeFailClosedForAdapter(deps, adp, &origEnv, origEnv.ApprovalID, token, fmt.Sprintf("malformed broker response: %v", err))
	}
	if err := waitResp.Envelope.Validate(); err != nil {
		return writeFailClosedForAdapter(deps, adp, &origEnv, origEnv.ApprovalID, token, fmt.Sprintf("invalid broker envelope: %v", err))
	}
	if err := waitResp.Decision.Validate(); err != nil {
		return writeFailClosedForAdapter(deps, adp, &origEnv, origEnv.ApprovalID, token, fmt.Sprintf("invalid broker decision: %v", err))
	}
	if waitResp.Decision.ApprovalID != waitResp.Envelope.ApprovalID {
		return writeFailClosedForAdapter(deps, adp, &origEnv, origEnv.ApprovalID, token, "broker response approvalId mismatch between envelope and decision")
	}
	if origEnv.ApprovalID != "" && waitResp.Envelope.ApprovalID != origEnv.ApprovalID {
		return writeFailClosedForAdapter(deps, adp, &origEnv, origEnv.ApprovalID, token, "broker response approvalId does not match requested approvalId")
	}

	// Preserve the vendor session ID expected by the adapter's replyCache,
	// and never allow a broker policy tier weaker than the adapter's full-input verdict.
	envForAdapter := waitResp.Envelope
	if vendorSessionID != "" {
		envForAdapter.SessionID = vendorSessionID
	}
	if policyTierRank(origEnv.PolicyTier) > policyTierRank(envForAdapter.PolicyTier) {
		envForAdapter.PolicyTier = origEnv.PolicyTier
	}

	decision := waitResp.Decision
	if decision.Allow {
		if envForAdapter.Status != proto.ApprovalApproved && envForAdapter.Status != proto.ApprovalAutoApproved {
			return writeFailClosedForAdapter(deps, adp, &origEnv, origEnv.ApprovalID, token, "non-approved broker envelope status cannot allow")
		}
		isAuto := decision.Source == proto.DecisionAutoPolicy || envForAdapter.Status == proto.ApprovalAutoApproved
		if isAuto && (origEnv.PolicyTier == proto.PolicyTierCEscalate || envForAdapter.PolicyTier == proto.PolicyTierCEscalate) {
			return writeFailClosedForAdapter(deps, adp, &origEnv, origEnv.ApprovalID, token, "auto_policy cannot approve tier_c_escalate action; denied fail-closed")
		}
	}

	body, adapterExit, err := adp.TranslateDecision(envForAdapter, decision)
	if len(bytes.TrimSpace(body)) > 0 {
		if err != nil {
			fmt.Fprintf(deps.stderr, "airtty-hook-bridge: %s\n", sanitizeBridgeMessage(fmt.Sprintf("adapter translate decision fail-closed: %v", err), token))
		}
		writeRawSingleLineJSON(deps.stdout, body)
		if err == nil && decision.Allow && adapterExit == exitCodeAllow {
			return exitCodeAllow
		}
		return exitCodeDenyBlock
	}

	return writeFailClosedForAdapter(deps, adp, &origEnv, origEnv.ApprovalID, token, fmt.Sprintf("adapter returned empty decision payload: %v", err))
}

func policyTierRank(tier proto.PolicyTier) int {
	switch tier {
	case proto.PolicyTierAAuto:
		return 1
	case proto.PolicyTierBAsk:
		return 2
	case proto.PolicyTierCEscalate:
		return 3
	default:
		return 3 // fail-closed on unknown tier
	}
}

func writeFailClosedForAdapter(
	deps bridgeDeps,
	adp agent.AgentAdapter,
	origEnv *proto.ApprovalEnvelope,
	approvalID string,
	token string,
	reason string,
) int {
	safeReason := sanitizeBridgeMessage(reason, token)
	if adp == nil {
		return writeFailClosedDeny(deps, approvalID, safeReason)
	}
	fmt.Fprintf(deps.stderr, "airtty-hook-bridge: fail-closed deny: %s\n", safeReason)

	nowMs := deps.now().UnixMilli()
	if nowMs <= 0 {
		nowMs = 1
	}

	var env proto.ApprovalEnvelope
	if origEnv != nil {
		env = *origEnv
		env.Status = proto.ApprovalDenied
		env.DecisionSource = proto.DecisionTimeoutDeny
	} else {
		env = proto.ApprovalEnvelope{
			ApprovalID:      firstNonEmpty(approvalID, "apr-failclosed"),
			SessionID:       "failclosed",
			AgentKind:       adp.Manifest().CanonicalAgentKind(),
			ToolName:        "unknown",
			RiskLevel:       proto.RiskHigh,
			PolicyTier:      proto.PolicyTierCEscalate,
			Status:          proto.ApprovalDenied,
			DecisionSource:  proto.DecisionTimeoutDeny,
			CreatedAtUnixMs: nowMs,
			ExpiresAtUnixMs: nowMs + 1000,
		}
	}
	dec := proto.ApprovalDecision{
		ApprovalID:      env.ApprovalID,
		Allow:           false,
		Source:          proto.DecisionTimeoutDeny,
		Reason:          safeReason,
		DecidedAtUnixMs: nowMs,
	}
	body, _, _ := adp.TranslateDecision(env, dec)
	if len(bytes.TrimSpace(body)) > 0 && json.Valid(body) {
		writeRawSingleLineJSON(deps.stdout, body)
		return exitCodeDenyBlock
	}
	return writeFailClosedDeny(deps, approvalID, safeReason)
}

func writeRawSingleLineJSON(w io.Writer, raw []byte) {
	var compacted bytes.Buffer
	if err := json.Compact(&compacted, bytes.TrimSpace(raw)); err == nil {
		compacted.WriteByte('\n')
		_, _ = w.Write(compacted.Bytes())
		return
	}
	cleaned := bytes.ReplaceAll(bytes.ReplaceAll(bytes.TrimSpace(raw), []byte("\r"), nil), []byte("\n"), []byte(" "))
	_, _ = w.Write(append(cleaned, '\n'))
}

func sanitizeBridgeMessage(msg, token string) string {
	s := strings.TrimSpace(msg)
	if token != "" {
		s = strings.ReplaceAll(s, token, "[REDACTED]")
	}
	s = strings.ReplaceAll(s, "\r", " ")
	s = strings.ReplaceAll(s, "\n", " ")
	return proto.RedactPreview(s, proto.DefaultMaxSummaryRunes)
}
