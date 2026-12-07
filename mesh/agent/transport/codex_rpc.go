package transport

import (
	"bufio"
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"strings"

	"sshmon/mesh/proto"
)

// Private Codex `app-server` stdio JSON-RPC 2.0 structs (isolated per N7).
type codexRPCEnvelope struct {
	JSONRPC string          `json:"jsonrpc"`
	ID      json.RawMessage `json:"id,omitempty"`
	Method  string          `json:"method,omitempty"`
	Params  json.RawMessage `json:"params,omitempty"`
}

type codexTurnParams struct {
	ThreadID string         `json:"threadId,omitempty"`
	TurnID   string         `json:"turnId,omitempty"`
	Status   string         `json:"status,omitempty"`
	Message  string         `json:"message,omitempty"`
	Turn     *codexTurnObj  `json:"turn,omitempty"`
	Error    *codexErrorObj `json:"error,omitempty"`
}

type codexTurnObj struct {
	ID     string         `json:"id,omitempty"`
	Status string         `json:"status,omitempty"`
	Error  *codexErrorObj `json:"error,omitempty"`
}

type codexErrorObj struct {
	Message string `json:"message,omitempty"`
}

type codexItemParams struct {
	ThreadID string        `json:"threadId,omitempty"`
	TurnID   string        `json:"turnId,omitempty"`
	ItemID   string        `json:"itemId,omitempty"`
	Delta    string        `json:"delta,omitempty"`
	Text     string        `json:"text,omitempty"`
	Item     *codexItemObj `json:"item,omitempty"`
}

type codexItemObj struct {
	ID               string          `json:"id,omitempty"`
	Type             string          `json:"type"`
	Status           string          `json:"status,omitempty"`
	Text             string          `json:"text,omitempty"`
	Summary          []string        `json:"summary,omitempty"`
	Command          json.RawMessage `json:"command,omitempty"`
	Tool             string          `json:"tool,omitempty"`
	Server           string          `json:"server,omitempty"`
	AggregatedOutput string          `json:"aggregatedOutput,omitempty"`
	ExitCode         *int            `json:"exitCode,omitempty"`
	Changes          []codexChange   `json:"changes,omitempty"`
	Error            *codexErrorObj  `json:"error,omitempty"`
}

type codexChange struct {
	Path string `json:"path,omitempty"`
	Kind string `json:"kind,omitempty"`
}

type codexCommandApprovalParams struct {
	ThreadID   string          `json:"threadId,omitempty"`
	TurnID     string          `json:"turnId,omitempty"`
	ItemID     string          `json:"itemId,omitempty"`
	ApprovalID string          `json:"approvalId,omitempty"`
	Command    json.RawMessage `json:"command"`
	Cwd        string          `json:"cwd,omitempty"`
	Reason     string          `json:"reason,omitempty"`
}

type codexFileApprovalParams struct {
	ThreadID   string        `json:"threadId,omitempty"`
	TurnID     string        `json:"turnId,omitempty"`
	ItemID     string        `json:"itemId,omitempty"`
	ApprovalID string        `json:"approvalId,omitempty"`
	Path       string        `json:"path,omitempty"`
	GrantRoot  string        `json:"grantRoot,omitempty"`
	Reason     string        `json:"reason,omitempty"`
	Changes    []codexChange `json:"changes,omitempty"`
}

// BuildCodexApprovalResponse encodes a canonical ApprovalDecision into a Codex
// `app-server` JSON-RPC 2.0 approval decision response.
func BuildCodexApprovalResponse(rpcID json.RawMessage, decision proto.ApprovalDecision) ([]byte, error) {
	canonID, _, err := validateRPCID(rpcID)
	if err != nil {
		return nil, err
	}
	if err := decision.Validate(); err != nil {
		return nil, fmt.Errorf("invalid approval decision: %w", err)
	}

	var verdict string
	switch {
	case decision.Allow && decision.EffectiveScope() == proto.ApprovalScopeWorkspace:
		verdict = "acceptForSession"
	case decision.Allow:
		verdict = "accept"
	case decision.Source == proto.DecisionTimeoutDeny:
		verdict = "cancel"
	default:
		verdict = "decline"
	}

	resp := struct {
		JSONRPC string            `json:"jsonrpc"`
		ID      json.RawMessage   `json:"id"`
		Result  map[string]string `json:"result"`
	}{
		JSONRPC: "2.0",
		ID:      canonID,
		Result: map[string]string{
			"decision": verdict,
		},
	}
	return json.Marshal(resp)
}

// ParseCodexRPCLine parses one <= 1 MiB Codex `app-server` JSON-RPC 2.0 stdio line
// into strictly canonical AirTTY Agent Protocol v1 types and StructuredEntry records.
func ParseCodexRPCLine(line []byte, sctx SessionContext, seq int64) (TranslationResult, error) {
	if seq < 0 {
		return TranslationResult{}, fmt.Errorf("%w: seq must be non-negative", ErrInvalidParams)
	}
	trimmed, err := validateLineBytes(line)
	if err != nil {
		return TranslationResult{}, err
	}
	sid, err := sctx.effectiveSessionID()
	if err != nil {
		return TranslationResult{}, err
	}
	var env codexRPCEnvelope
	if err := decodeSingleJSONObject(trimmed, &env); err != nil {
		return TranslationResult{}, err
	}
	if env.JSONRPC != "2.0" {
		return TranslationResult{}, fmt.Errorf("%w: expected jsonrpc 2.0", ErrInvalidJSONRPC)
	}
	method := strings.TrimSpace(env.Method)
	if method == "" {
		return TranslationResult{}, fmt.Errorf("%w: missing method", ErrInvalidJSONRPC)
	}
	pBytes, perr := mustObjectParams(env.Params)
	if perr != nil {
		return TranslationResult{}, perr
	}

	nowMs := sctx.effectiveNowMs()
	agentKind := sctx.effectiveAgentKind(proto.AgentKindCodex)
	adapterID := sctx.effectiveAdapterID("codex")
	nodeID := RedactAndClamp(sctx.NodeID, MaxTranscriptIDBytes)
	wsID := RedactAndClamp(sctx.WorkspaceID, MaxTranscriptIDBytes)

	switch method {
	case "turn/started", "turn/start":
		var p codexTurnParams
		if err := decodeSingleJSONObject(pBytes, &p); err != nil {
			return TranslationResult{}, err
		}
		summary := firstNonEmptyString(p.Message, "Turn started")
		return makeSimpleResult(sid, wsID, nodeID, adapterID, agentKind, seq, nowMs,
			proto.EventTurnWorking, proto.TurnStateThinking,
			EntryTurnStart, StatusRunning, "Turn started", summary, "")

	case "turn/completed", "turn/complete":
		var p codexTurnParams
		if err := decodeSingleJSONObject(pBytes, &p); err != nil {
			return TranslationResult{}, err
		}
		status := strings.ToLower(strings.TrimSpace(p.Status))
		errMsg := ""
		if p.Turn != nil {
			if status == "" {
				status = strings.ToLower(strings.TrimSpace(p.Turn.Status))
			}
			if p.Turn.Error != nil {
				errMsg = p.Turn.Error.Message
			}
		}
		if errMsg == "" && p.Error != nil {
			errMsg = p.Error.Message
		}
		switch status {
		case "failed", "error":
			return makeSimpleResult(sid, wsID, nodeID, adapterID, agentKind, seq, nowMs,
				proto.EventTurnFailed, proto.TurnStateError,
				EntryError, StatusError, "Turn failed", firstNonEmptyString(errMsg, p.Message, "turn failed"), "")
		case "interrupted", "cancelled", "canceled":
			return makeSimpleResult(sid, wsID, nodeID, adapterID, agentKind, seq, nowMs,
				proto.EventTurnCompleted, proto.TurnStateTurnDone,
				EntryTurnStop, StatusDenied, "Turn interrupted", firstNonEmptyString(p.Message, status), "")
		default:
			return makeSimpleResult(sid, wsID, nodeID, adapterID, agentKind, seq, nowMs,
				proto.EventTurnCompleted, proto.TurnStateTurnDone,
				EntryTurnStop, StatusOK, "Turn completed", firstNonEmptyString(p.Message, "completed"), "")
		}

	case "turn/failed", "turn/error":
		var p codexTurnParams
		if err := decodeSingleJSONObject(pBytes, &p); err != nil {
			return TranslationResult{}, err
		}
		errMsg := p.Message
		if p.Error != nil && strings.TrimSpace(p.Error.Message) != "" {
			errMsg = p.Error.Message
		}
		return makeSimpleResult(sid, wsID, nodeID, adapterID, agentKind, seq, nowMs,
			proto.EventTurnFailed, proto.TurnStateError,
			EntryError, StatusError, "Turn failed", firstNonEmptyString(errMsg, "codex turn failed"), "")

	case "item/started":
		var p codexItemParams
		if err := decodeSingleJSONObject(pBytes, &p); err != nil {
			return TranslationResult{}, err
		}
		if p.Item == nil || strings.TrimSpace(p.Item.Type) == "" {
			return TranslationResult{}, fmt.Errorf("%w: item/started requires item.type", ErrInvalidParams)
		}
		return translateCodexItem(p.Item, false, sid, wsID, nodeID, adapterID, agentKind, seq, nowMs)

	case "item/completed":
		var p codexItemParams
		if err := decodeSingleJSONObject(pBytes, &p); err != nil {
			return TranslationResult{}, err
		}
		if p.Item == nil || strings.TrimSpace(p.Item.Type) == "" {
			return TranslationResult{}, fmt.Errorf("%w: item/completed requires item.type", ErrInvalidParams)
		}
		return translateCodexItem(p.Item, true, sid, wsID, nodeID, adapterID, agentKind, seq, nowMs)

	case "item/agentMessage/delta":
		var p codexItemParams
		if err := decodeSingleJSONObject(pBytes, &p); err != nil {
			return TranslationResult{}, err
		}
		body := firstNonEmptyString(p.Delta, p.Text)
		return makeSimpleResult(sid, wsID, nodeID, adapterID, agentKind, seq, nowMs,
			proto.EventTurnWorking, proto.TurnStateThinking,
			EntryAssistantText, StatusRunning, "Assistant", body, "")

	case "item/reasoning/summaryTextDelta", "item/reasoning/textDelta":
		var p codexItemParams
		if err := decodeSingleJSONObject(pBytes, &p); err != nil {
			return TranslationResult{}, err
		}
		body := firstNonEmptyString(p.Delta, p.Text)
		return makeSimpleResult(sid, wsID, nodeID, adapterID, agentKind, seq, nowMs,
			proto.EventTurnWorking, proto.TurnStateThinking,
			EntryThoughtSummary, StatusRunning, "Thinking", body, "")

	case "item/commandExecution/outputDelta":
		var p codexItemParams
		if err := decodeSingleJSONObject(pBytes, &p); err != nil {
			return TranslationResult{}, err
		}
		body := firstNonEmptyString(p.Delta, p.Text)
		return makeSimpleResult(sid, wsID, nodeID, adapterID, agentKind, seq, nowMs,
			proto.EventTurnWorking, proto.TurnStateToolRunning,
			EntryToolResult, StatusRunning, "Command output", body, "shell")

	case "item/commandExecution/requestApproval":
		canonID, idStr, idErr := validateRPCID(env.ID)
		if idErr != nil {
			return TranslationResult{}, idErr
		}
		var p codexCommandApprovalParams
		if err := decodeSingleJSONObject(pBytes, &p); err != nil {
			return TranslationResult{}, err
		}
		cmdStr := decodeCodexCommand(p.Command)
		if strings.TrimSpace(cmdStr) == "" {
			return TranslationResult{}, fmt.Errorf("%w: commandExecution approval requires command", ErrInvalidParams)
		}
		approvalID := firstNonEmptyString(p.ApprovalID, p.ItemID, "codex-cmd-"+idStr)
		approval, aerr := buildCanonicalApproval(
			sctx, agentKind, approvalID, []string{"shell"}, "command_execution", cmdStr, cmdStr, []string{p.Cwd}, nowMs,
		)
		if aerr != nil {
			return TranslationResult{}, aerr
		}
		return makeApprovalResult(canonID, approval, sid, wsID, nodeID, adapterID, agentKind, seq, nowMs,
			firstNonEmptyString(p.Reason, "Approve command: "+approval.CommandPreviewRedacted))

	case "item/fileChange/requestApproval":
		canonID, idStr, idErr := validateRPCID(env.ID)
		if idErr != nil {
			return TranslationResult{}, idErr
		}
		var p codexFileApprovalParams
		if err := decodeSingleJSONObject(pBytes, &p); err != nil {
			return TranslationResult{}, err
		}
		var candidatePaths []string
		if strings.TrimSpace(p.Path) != "" {
			candidatePaths = append(candidatePaths, p.Path)
		}
		if strings.TrimSpace(p.GrantRoot) != "" {
			candidatePaths = append(candidatePaths, p.GrantRoot)
		}
		for _, ch := range p.Changes {
			if strings.TrimSpace(ch.Path) != "" {
				candidatePaths = append(candidatePaths, ch.Path)
			}
		}
		if len(candidatePaths) == 0 {
			return TranslationResult{}, fmt.Errorf("%w: fileChange approval requires path, grantRoot, or changes", ErrInvalidParams)
		}
		previewRaw := summarizeCodexChanges(candidatePaths[0], p.Changes, p.Reason)
		approvalID := firstNonEmptyString(p.ApprovalID, p.ItemID, "codex-file-"+idStr)
		// Pass empty policyCommand so formatted change descriptions are not evaluated as shell commands;
		// keep previewRaw strictly for CommandPreviewRedacted.
		approval, aerr := buildCanonicalApproval(
			sctx, agentKind, approvalID, []string{"edit"}, "file_change", "", previewRaw, candidatePaths, nowMs,
		)
		if aerr != nil {
			return TranslationResult{}, aerr
		}
		return makeApprovalResult(canonID, approval, sid, wsID, nodeID, adapterID, agentKind, seq, nowMs,
			firstNonEmptyString(p.Reason, "Approve file change: "+approval.TargetPath))

	default:
		return TranslationResult{}, fmt.Errorf("%w: %q", ErrUnknownMethod, RedactAndClamp(method, 64))
	}
}

// ParseCodexRPCStream reads newline-delimited Codex app-server JSON-RPC 2.0 lines
// with a strict <= 1 MiB line cap.
func ParseCodexRPCStream(r io.Reader, sctx SessionContext) ([]TranslationResult, error) {
	br := bufio.NewReaderSize(r, 16*1024)
	var out []TranslationResult
	var seq int64
	for {
		line, err := readBoundedLine(br)
		if errors.Is(err, io.EOF) {
			return out, nil
		}
		if err != nil {
			return nil, err
		}
		if len(bytes.TrimSpace(line)) == 0 {
			continue
		}
		seq++
		res, perr := ParseCodexRPCLine(line, sctx, seq)
		if perr != nil {
			return nil, fmt.Errorf("line %d: %w", seq, perr)
		}
		out = append(out, res)
	}
}

func translateCodexItem(
	item *codexItemObj,
	completed bool,
	sid, wsID, nodeID, adapterID string,
	agentKind proto.AgentKind,
	seq, nowMs int64,
) (TranslationResult, error) {
	itemType := strings.TrimSpace(item.Type)
	status := StatusRunning
	if completed {
		status = mapACPStatus(item.Status, StatusOK)
		if item.ExitCode != nil && *item.ExitCode != 0 && status == StatusOK {
			status = StatusError
		}
		if item.Error != nil && strings.TrimSpace(item.Error.Message) != "" {
			status = StatusError
		}
	}

	switch itemType {
	case "agentMessage":
		return makeSimpleResult(sid, wsID, nodeID, adapterID, agentKind, seq, nowMs,
			proto.EventTurnWorking, proto.TurnStateThinking,
			EntryAssistantText, status, "Assistant", item.Text, "")

	case "reasoning":
		body := strings.TrimSpace(strings.Join(item.Summary, " "))
		if body == "" {
			body = item.Text
		}
		return makeSimpleResult(sid, wsID, nodeID, adapterID, agentKind, seq, nowMs,
			proto.EventTurnWorking, proto.TurnStateThinking,
			EntryThoughtSummary, status, "Thinking", body, "")

	case "commandExecution":
		cmd := decodeCodexCommand(item.Command)
		ek := EntryToolCall
		title := "Run command"
		body := cmd
		if completed {
			ek = EntryToolResult
			title = "Command result"
			if item.AggregatedOutput != "" {
				body = item.AggregatedOutput
			} else if item.ExitCode != nil {
				body = fmt.Sprintf("%s (exit %d)", cmd, *item.ExitCode)
			}
		}
		return makeSimpleResult(sid, wsID, nodeID, adapterID, agentKind, seq, nowMs,
			proto.EventTurnWorking, proto.TurnStateToolRunning,
			ek, status, title, body, "shell")

	case "fileChange":
		ek := EntryToolCall
		title := "File change"
		if completed {
			ek = EntryToolResult
			title = "File change applied"
		}
		body := summarizeCodexChanges("", item.Changes, item.Text)
		return makeSimpleResult(sid, wsID, nodeID, adapterID, agentKind, seq, nowMs,
			proto.EventTurnWorking, proto.TurnStateToolRunning,
			ek, status, title, body, "edit")

	case "mcpToolCall":
		tool := firstNonEmptyString(item.Tool, "mcp")
		ek := EntryToolCall
		title := "Tool call: " + tool
		if completed {
			ek = EntryToolResult
			title = "Tool result: " + tool
		}
		body := item.Text
		if item.Error != nil && strings.TrimSpace(item.Error.Message) != "" {
			body = item.Error.Message
		}
		return makeSimpleResult(sid, wsID, nodeID, adapterID, agentKind, seq, nowMs,
			proto.EventTurnWorking, proto.TurnStateToolRunning,
			ek, status, title, body, tool)

	default:
		return TranslationResult{}, fmt.Errorf("%w: codex item type %q", ErrUnknownUpdateKind, RedactAndClamp(itemType, 64))
	}
}

func decodeCodexCommand(raw json.RawMessage) string {
	trimmed := bytes.TrimSpace(raw)
	if len(trimmed) == 0 || bytes.Equal(trimmed, []byte("null")) {
		return ""
	}
	if trimmed[0] == '"' {
		var s string
		if json.Unmarshal(trimmed, &s) == nil {
			return s
		}
	}
	if trimmed[0] == '[' {
		var parts []string
		if json.Unmarshal(trimmed, &parts) == nil {
			return strings.Join(parts, " ")
		}
	}
	return ""
}

func summarizeCodexChanges(primary string, changes []codexChange, reason string) string {
	if len(changes) > 0 {
		parts := make([]string, 0, len(changes))
		for _, ch := range changes {
			p := strings.TrimSpace(ch.Path)
			if p == "" {
				continue
			}
			if k := strings.TrimSpace(ch.Kind); k != "" {
				parts = append(parts, k+" "+p)
			} else {
				parts = append(parts, p)
			}
		}
		if len(parts) > 0 {
			return strings.Join(parts, ", ")
		}
	}
	return firstNonEmptyString(primary, reason)
}

func makeSimpleResult(
	sid, wsID, nodeID, adapterID string,
	agentKind proto.AgentKind,
	seq, nowMs int64,
	evKind proto.AgentEventKind,
	turnState proto.TurnState,
	entryKind EntryKind,
	entryStatus EntryStatus,
	title, body, toolName string,
) (TranslationResult, error) {
	ev := &proto.AgentEvent{
		EventID:          newCanonicalEventID("tr"),
		SessionID:        sid,
		WorkspaceID:      wsID,
		NodeID:           nodeID,
		Seq:              seq,
		Kind:             evKind,
		AgentKind:        agentKind,
		Source:           proto.IntegrationAdapterL1,
		TurnState:        turnState,
		SummaryRedacted:  proto.RedactPreview(firstNonEmptyString(body, title), proto.DefaultMaxSummaryRunes),
		OccurredAtUnixMs: nowMs,
	}
	if err := ev.Validate(); err != nil {
		return TranslationResult{}, err
	}
	entry := SanitizeEntry(StructuredEntry{
		Seq:              seq,
		SessionID:        sid,
		NodeID:           nodeID,
		AdapterID:        adapterID,
		Kind:             entryKind,
		Title:            title,
		BodyRedacted:     body,
		ToolName:         toolName,
		Status:           entryStatus,
		OccurredAtUnixMs: nowMs,
	})
	return TranslationResult{Event: ev, Entries: []StructuredEntry{entry}}, nil
}

func makeApprovalResult(
	canonID json.RawMessage,
	approval *proto.ApprovalEnvelope,
	sid, wsID, nodeID, adapterID string,
	agentKind proto.AgentKind,
	seq, nowMs int64,
	rawSummary string,
) (TranslationResult, error) {
	summary := proto.RedactPreview(rawSummary, proto.DefaultMaxSummaryRunes)
	ev := &proto.AgentEvent{
		EventID:          newCanonicalEventID("tr"),
		SessionID:        sid,
		WorkspaceID:      wsID,
		NodeID:           nodeID,
		Seq:              seq,
		Kind:             proto.EventApprovalRequested,
		AgentKind:        agentKind,
		Source:           proto.IntegrationAdapterL1,
		TurnState:        proto.TurnStateWaitingApproval,
		SummaryRedacted:  summary,
		OccurredAtUnixMs: nowMs,
		Approval:         approval,
	}
	if err := ev.Validate(); err != nil {
		return TranslationResult{}, err
	}
	entry := SanitizeEntry(StructuredEntry{
		Seq:              seq,
		SessionID:        sid,
		NodeID:           nodeID,
		AdapterID:        adapterID,
		Kind:             EntryApproval,
		Title:            "Approval requested: " + approval.ToolName,
		BodyRedacted:     firstNonEmptyString(approval.CommandPreviewRedacted, summary),
		ToolName:         approval.ToolName,
		Status:           StatusPending,
		OccurredAtUnixMs: nowMs,
	})
	return TranslationResult{
		Event:        ev,
		Approval:     approval,
		Entries:      []StructuredEntry{entry},
		RPCRequestID: canonID,
	}, nil
}
