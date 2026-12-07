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

// Private vendor ACP JSON-RPC 2.0 wire structs (strictly isolated per N7).
type acpEnvelope struct {
	JSONRPC string          `json:"jsonrpc"`
	ID      json.RawMessage `json:"id,omitempty"`
	Method  string          `json:"method,omitempty"`
	Params  json.RawMessage `json:"params,omitempty"`
	Result  json.RawMessage `json:"result,omitempty"`
	Error   *acpRPCError    `json:"error,omitempty"`
}

type acpRPCError struct {
	Code    int    `json:"code"`
	Message string `json:"message"`
}

type acpInitializeParams struct {
	ProtocolVersion any            `json:"protocolVersion,omitempty"`
	ClientInfo      *acpClientInfo `json:"clientInfo,omitempty"`
}

type acpClientInfo struct {
	Name    string `json:"name,omitempty"`
	Version string `json:"version,omitempty"`
}

type acpInitializeResult struct {
	ProtocolVersion any    `json:"protocolVersion,omitempty"`
	SessionID       string `json:"sessionId,omitempty"`
}

type acpSessionNewParams struct {
	Cwd string `json:"cwd,omitempty"`
}

type acpSessionUpdateParams struct {
	SessionID string           `json:"sessionId,omitempty"`
	Update    *acpUpdateObject `json:"update"`
}

type acpUpdateObject struct {
	SessionUpdate string          `json:"sessionUpdate"`
	Title         string          `json:"title,omitempty"`
	Kind          string          `json:"kind,omitempty"`
	Status        string          `json:"status,omitempty"`
	ToolCallID    string          `json:"toolCallId,omitempty"`
	ToolName      string          `json:"toolName,omitempty"`
	Text          string          `json:"text,omitempty"`
	Message       string          `json:"message,omitempty"`
	Reason        string          `json:"reason,omitempty"`
	StopReason    string          `json:"stopReason,omitempty"`
	Content       json.RawMessage `json:"content,omitempty"`
	RawInput      json.RawMessage `json:"rawInput,omitempty"`
	RawOutput     json.RawMessage `json:"rawOutput,omitempty"`
	Entries       []acpPlanEntry  `json:"entries,omitempty"`
}

type acpPlanEntry struct {
	Content string `json:"content,omitempty"`
	Status  string `json:"status,omitempty"`
}

type acpContentBlock struct {
	Type    string           `json:"type,omitempty"`
	Text    string           `json:"text,omitempty"`
	Content *acpContentBlock `json:"content,omitempty"`
}

type acpPermissionParams struct {
	SessionID string          `json:"sessionId,omitempty"`
	ToolCall  *acpToolCallRef `json:"toolCall"`
	Options   []acpPermOption `json:"options,omitempty"`
	Reason    string          `json:"reason,omitempty"`
}

type acpToolCallRef struct {
	ToolCallID string            `json:"toolCallId,omitempty"`
	Title      string            `json:"title,omitempty"`
	Kind       string            `json:"kind,omitempty"`
	ToolName   string            `json:"toolName,omitempty"`
	Status     string            `json:"status,omitempty"`
	Locations  []acpToolLocation `json:"locations,omitempty"`
	RawInput   json.RawMessage   `json:"rawInput,omitempty"`
}

type acpToolLocation struct {
	Path string `json:"path,omitempty"`
}

type acpPermOption struct {
	OptionID string `json:"optionId,omitempty"`
	Name     string `json:"name,omitempty"`
	Kind     string `json:"kind,omitempty"`
}

// BuildACPInitializeRequest builds a single-line JSON-RPC 2.0 ACP `initialize` request
// for official vendor CLIs (`gemini --acp`, `agy acp`, `opencode acp`).
func BuildACPInitializeRequest(id any, clientName, clientVersion string) ([]byte, error) {
	canonID, err := marshalRPCIDValue(id)
	if err != nil {
		return nil, err
	}
	name := strings.TrimSpace(clientName)
	if name == "" {
		name = proto.BrandSlug
	}
	ver := strings.TrimSpace(clientVersion)
	if ver == "" {
		ver = proto.AgentProtocolVersion
	}
	req := struct {
		JSONRPC string          `json:"jsonrpc"`
		ID      json.RawMessage `json:"id"`
		Method  string          `json:"method"`
		Params  map[string]any  `json:"params"`
	}{
		JSONRPC: "2.0",
		ID:      canonID,
		Method:  "initialize",
		Params: map[string]any{
			"protocolVersion": 1,
			"clientInfo": map[string]string{
				"name":    RedactAndClamp(name, 64),
				"version": RedactAndClamp(ver, 32),
			},
			"clientCapabilities": map[string]any{},
		},
	}
	return json.Marshal(req)
}

// BuildACPSessionNewRequest builds a single-line JSON-RPC 2.0 ACP `session/new` request.
func BuildACPSessionNewRequest(id any, cwd string) ([]byte, error) {
	canonID, err := marshalRPCIDValue(id)
	if err != nil {
		return nil, err
	}
	cleanCwd := strings.TrimSpace(cwd)
	if cleanCwd == "" || strings.ContainsAny(cleanCwd, "\x00\r\n") {
		return nil, fmt.Errorf("%w: cwd must be a non-empty path without control characters", ErrInvalidParams)
	}
	req := struct {
		JSONRPC string          `json:"jsonrpc"`
		ID      json.RawMessage `json:"id"`
		Method  string          `json:"method"`
		Params  map[string]any  `json:"params"`
	}{
		JSONRPC: "2.0",
		ID:      canonID,
		Method:  "session/new",
		Params: map[string]any{
			"cwd":        cleanCwd,
			"mcpServers": []any{},
		},
	}
	return json.Marshal(req)
}

// BuildACPPermissionResponse encodes a canonical ApprovalDecision into an ACP
// JSON-RPC 2.0 response for `session/request_permission`.
func BuildACPPermissionResponse(rpcID json.RawMessage, decision proto.ApprovalDecision, allowOptionID, denyOptionID string) ([]byte, error) {
	canonID, _, err := validateRPCID(rpcID)
	if err != nil {
		return nil, err
	}
	if err := decision.Validate(); err != nil {
		return nil, fmt.Errorf("invalid approval decision: %w", err)
	}

	var outcome map[string]string
	if decision.Allow {
		opt := strings.TrimSpace(allowOptionID)
		if opt == "" {
			if decision.EffectiveScope() == proto.ApprovalScopeWorkspace {
				opt = "allow_always"
			} else {
				opt = "allow_once"
			}
		}
		if strings.ContainsAny(opt, "\x00\r\n") || len(opt) > MaxTranscriptIDBytes {
			return nil, fmt.Errorf("%w: invalid allowOptionID", ErrInvalidParams)
		}
		outcome = map[string]string{
			"outcome":  "selected",
			"optionId": opt,
		}
	} else if decision.Source == proto.DecisionTimeoutDeny && strings.TrimSpace(denyOptionID) == "" {
		outcome = map[string]string{
			"outcome": "cancelled",
		}
	} else {
		opt := strings.TrimSpace(denyOptionID)
		if opt == "" {
			opt = "reject_once"
		}
		if strings.ContainsAny(opt, "\x00\r\n") || len(opt) > MaxTranscriptIDBytes {
			return nil, fmt.Errorf("%w: invalid denyOptionID", ErrInvalidParams)
		}
		outcome = map[string]string{
			"outcome":  "selected",
			"optionId": opt,
		}
	}

	resp := struct {
		JSONRPC string          `json:"jsonrpc"`
		ID      json.RawMessage `json:"id"`
		Result  map[string]any  `json:"result"`
	}{
		JSONRPC: "2.0",
		ID:      canonID,
		Result: map[string]any{
			"outcome": outcome,
		},
	}
	return json.Marshal(resp)
}

// ParseACPLine parses one <= 1 MiB stdio JSON-RPC 2.0 line from an ACP vendor CLI
// (`gemini --acp`, `agy acp`, `opencode acp`) into strictly canonical AirTTY structures.
func ParseACPLine(line []byte, sctx SessionContext, seq int64) (TranslationResult, error) {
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
	var env acpEnvelope
	if err := decodeSingleJSONObject(trimmed, &env); err != nil {
		return TranslationResult{}, err
	}
	if env.JSONRPC != "2.0" {
		return TranslationResult{}, fmt.Errorf("%w: expected jsonrpc 2.0", ErrInvalidJSONRPC)
	}
	nowMs := sctx.effectiveNowMs()
	agentKind := sctx.effectiveAgentKind(proto.AgentKindOther)
	adapterID := sctx.effectiveAdapterID(string(agentKind))
	nodeID := RedactAndClamp(sctx.NodeID, MaxTranscriptIDBytes)
	wsID := RedactAndClamp(sctx.WorkspaceID, MaxTranscriptIDBytes)

	// Response envelope (method empty): requires valid non-null id and either result or error.
	if strings.TrimSpace(env.Method) == "" {
		canonID, idStr, idErr := validateRPCID(env.ID)
		if idErr != nil {
			return TranslationResult{}, idErr
		}
		if env.Error != nil && len(bytes.TrimSpace(env.Result)) > 0 {
			return TranslationResult{}, fmt.Errorf("%w: response cannot carry both result and error", ErrInvalidJSONRPC)
		}
		if env.Error != nil {
			summary := proto.RedactPreview(fmt.Sprintf("ACP error (%d): %s", env.Error.Code, env.Error.Message), proto.DefaultMaxSummaryRunes)
			ev := &proto.AgentEvent{
				EventID:          newCanonicalEventID("acp"),
				SessionID:        sid,
				WorkspaceID:      wsID,
				NodeID:           nodeID,
				Seq:              seq,
				Kind:             proto.EventTurnFailed,
				AgentKind:        agentKind,
				Source:           proto.IntegrationAdapterL1,
				TurnState:        proto.TurnStateError,
				SummaryRedacted:  summary,
				OccurredAtUnixMs: nowMs,
			}
			entry := SanitizeEntry(StructuredEntry{
				Seq:              seq,
				SessionID:        sid,
				NodeID:           nodeID,
				AdapterID:        adapterID,
				Kind:             EntryError,
				Title:            "ACP request failed",
				BodyRedacted:     summary,
				Status:           StatusError,
				OccurredAtUnixMs: nowMs,
			})
			return TranslationResult{Event: ev, Entries: []StructuredEntry{entry}, RPCRequestID: canonID}, nil
		}
		resBytes, perr := mustObjectParams(env.Result)
		if perr != nil {
			return TranslationResult{}, fmt.Errorf("%w: response missing result object", ErrInvalidJSONRPC)
		}
		var initRes acpInitializeResult
		if err := decodeSingleJSONObject(resBytes, &initRes); err != nil {
			return TranslationResult{}, err
		}
		protoVer := ""
		if initRes.ProtocolVersion != nil {
			protoVer = RedactAndClamp(fmt.Sprint(initRes.ProtocolVersion), 32)
		}
		method := "initialize"
		title := "ACP initialized"
		summary := "ACP session initialized"
		if strings.TrimSpace(initRes.SessionID) != "" {
			method = "session/new"
			title = "ACP session created"
			summary = "ACP session created"
		} else if protoVer == "" {
			return TranslationResult{}, fmt.Errorf("%w: unrecognized ACP response for id %s", ErrInvalidParams, idStr)
		}
		ev := &proto.AgentEvent{
			EventID:          newCanonicalEventID("acp"),
			SessionID:        sid,
			WorkspaceID:      wsID,
			NodeID:           nodeID,
			Seq:              seq,
			Kind:             proto.EventSessionStarted,
			AgentKind:        agentKind,
			Source:           proto.IntegrationAdapterL1,
			TurnState:        proto.TurnStateIdle,
			SummaryRedacted:  proto.RedactPreview(summary, proto.DefaultMaxSummaryRunes),
			OccurredAtUnixMs: nowMs,
		}
		entry := SanitizeEntry(StructuredEntry{
			Seq:              seq,
			SessionID:        sid,
			NodeID:           nodeID,
			AdapterID:        adapterID,
			Kind:             EntryTurnStart,
			Title:            title,
			BodyRedacted:     summary,
			Status:           StatusOK,
			OccurredAtUnixMs: nowMs,
		})
		return TranslationResult{
			Event:           ev,
			Entries:         []StructuredEntry{entry},
			RPCRequestID:    canonID,
			HandshakeMethod: method,
			ProtocolVersion: protoVer,
		}, nil
	}

	switch env.Method {
	case "initialize":
		canonID, _, idErr := validateRPCID(env.ID)
		if idErr != nil {
			return TranslationResult{}, idErr
		}
		pBytes, perr := mustObjectParams(env.Params)
		if perr != nil {
			return TranslationResult{}, perr
		}
		var p acpInitializeParams
		if err := decodeSingleJSONObject(pBytes, &p); err != nil {
			return TranslationResult{}, err
		}
		if p.ProtocolVersion == nil {
			return TranslationResult{}, fmt.Errorf("%w: initialize requires protocolVersion", ErrInvalidParams)
		}
		ver := RedactAndClamp(fmt.Sprint(p.ProtocolVersion), 32)
		summary := "ACP initialize handshake"
		if p.ClientInfo != nil && strings.TrimSpace(p.ClientInfo.Name) != "" {
			summary = "ACP initialize from " + proto.RedactPreview(p.ClientInfo.Name, 64)
		}
		ev := &proto.AgentEvent{
			EventID:          newCanonicalEventID("acp"),
			SessionID:        sid,
			WorkspaceID:      wsID,
			NodeID:           nodeID,
			Seq:              seq,
			Kind:             proto.EventSessionStarted,
			AgentKind:        agentKind,
			Source:           proto.IntegrationAdapterL1,
			TurnState:        proto.TurnStateIdle,
			SummaryRedacted:  proto.RedactPreview(summary, proto.DefaultMaxSummaryRunes),
			OccurredAtUnixMs: nowMs,
		}
		entry := SanitizeEntry(StructuredEntry{
			Seq:              seq,
			SessionID:        sid,
			NodeID:           nodeID,
			AdapterID:        adapterID,
			Kind:             EntryTurnStart,
			Title:            "ACP initialize",
			BodyRedacted:     summary,
			Status:           StatusRunning,
			OccurredAtUnixMs: nowMs,
		})
		return TranslationResult{
			Event:           ev,
			Entries:         []StructuredEntry{entry},
			RPCRequestID:    canonID,
			HandshakeMethod: "initialize",
			ProtocolVersion: ver,
		}, nil

	case "session/new":
		canonID, _, idErr := validateRPCID(env.ID)
		if idErr != nil {
			return TranslationResult{}, idErr
		}
		pBytes, perr := mustObjectParams(env.Params)
		if perr != nil {
			return TranslationResult{}, perr
		}
		var p acpSessionNewParams
		if err := decodeSingleJSONObject(pBytes, &p); err != nil {
			return TranslationResult{}, err
		}
		summary := "New ACP session requested"
		if strings.TrimSpace(p.Cwd) != "" {
			summary = "New ACP session in " + proto.RedactPreview(p.Cwd, 160)
		}
		ev := &proto.AgentEvent{
			EventID:          newCanonicalEventID("acp"),
			SessionID:        sid,
			WorkspaceID:      wsID,
			NodeID:           nodeID,
			Seq:              seq,
			Kind:             proto.EventSessionStarted,
			AgentKind:        agentKind,
			Source:           proto.IntegrationAdapterL1,
			TurnState:        proto.TurnStateIdle,
			SummaryRedacted:  proto.RedactPreview(summary, proto.DefaultMaxSummaryRunes),
			OccurredAtUnixMs: nowMs,
		}
		entry := SanitizeEntry(StructuredEntry{
			Seq:              seq,
			SessionID:        sid,
			NodeID:           nodeID,
			AdapterID:        adapterID,
			Kind:             EntryTurnStart,
			Title:            "Session started",
			BodyRedacted:     summary,
			Status:           StatusRunning,
			OccurredAtUnixMs: nowMs,
		})
		return TranslationResult{
			Event:           ev,
			Entries:         []StructuredEntry{entry},
			RPCRequestID:    canonID,
			HandshakeMethod: "session/new",
		}, nil

	case "session/update":
		pBytes, perr := mustObjectParams(env.Params)
		if perr != nil {
			return TranslationResult{}, perr
		}
		var p acpSessionUpdateParams
		if err := decodeSingleJSONObject(pBytes, &p); err != nil {
			return TranslationResult{}, err
		}
		if p.Update == nil || strings.TrimSpace(p.Update.SessionUpdate) == "" {
			return TranslationResult{}, fmt.Errorf("%w: session/update requires update.sessionUpdate", ErrInvalidParams)
		}
		return translateACPUpdate(p.Update, sid, wsID, nodeID, adapterID, agentKind, seq, nowMs)

	case "session/request_permission":
		canonID, idStr, idErr := validateRPCID(env.ID)
		if idErr != nil {
			return TranslationResult{}, idErr
		}
		pBytes, perr := mustObjectParams(env.Params)
		if perr != nil {
			return TranslationResult{}, perr
		}
		var p acpPermissionParams
		if err := decodeSingleJSONObject(pBytes, &p); err != nil {
			return TranslationResult{}, err
		}
		if p.ToolCall == nil {
			return TranslationResult{}, fmt.Errorf("%w: session/request_permission requires toolCall", ErrInvalidParams)
		}
		mappedKind := mapACPToolKind(p.ToolCall.Kind)
		var candidateTools []string
		if strings.TrimSpace(p.ToolCall.ToolName) != "" {
			candidateTools = append(candidateTools, p.ToolCall.ToolName)
		}
		if mappedKind != "" {
			candidateTools = append(candidateTools, mappedKind)
		}
		if len(candidateTools) == 0 && strings.TrimSpace(p.ToolCall.Title) != "" {
			candidateTools = append(candidateTools, p.ToolCall.Title)
		}
		if len(candidateTools) == 0 {
			return TranslationResult{}, fmt.Errorf("%w: session/request_permission toolCall missing identity", ErrInvalidParams)
		}
		rawCmd := extractACPRawCommand(p.ToolCall.RawInput, p.ToolCall.Title, p.Reason)
		candidatePaths := make([]string, 0, len(p.ToolCall.Locations)+2)
		for _, loc := range p.ToolCall.Locations {
			if strings.TrimSpace(loc.Path) != "" {
				candidatePaths = append(candidatePaths, loc.Path)
			}
		}
		candidatePaths = append(candidatePaths, extractJSONFieldStrings(
			p.ToolCall.RawInput,
			"path", "paths", "file_path", "filePath", "file_paths", "filePaths",
			"targetPath", "target_path", "destination", "dest", "source", "src", "cwd",
		)...)
		approvalID := firstNonEmptyString(p.ToolCall.ToolCallID, "acp-"+idStr)
		approval, aerr := buildCanonicalApproval(
			sctx,
			agentKind,
			approvalID,
			candidateTools,
			firstNonEmptyString(p.ToolCall.Kind, "tool_call"),
			rawCmd,
			rawCmd,
			candidatePaths,
			nowMs,
		)
		if aerr != nil {
			return TranslationResult{}, aerr
		}
		summary := proto.RedactPreview(firstNonEmptyString(p.ToolCall.Title, approval.ToolName+": "+approval.CommandPreviewRedacted), proto.DefaultMaxSummaryRunes)
		ev := &proto.AgentEvent{
			EventID:          newCanonicalEventID("acp"),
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
		if verr := ev.Validate(); verr != nil {
			return TranslationResult{}, verr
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

	default:
		return TranslationResult{}, fmt.Errorf("%w: %q", ErrUnknownMethod, RedactAndClamp(env.Method, 64))
	}
}

// ParseACPStream parses newline-delimited ACP JSON-RPC 2.0 records from r with a
// strict <= 1 MiB cap per line, skipping blank lines.
func ParseACPStream(r io.Reader, sctx SessionContext) ([]TranslationResult, error) {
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
		res, perr := ParseACPLine(line, sctx, seq)
		if perr != nil {
			return nil, fmt.Errorf("line %d: %w", seq, perr)
		}
		out = append(out, res)
	}
}

func translateACPUpdate(
	u *acpUpdateObject,
	sid, wsID, nodeID, adapterID string,
	agentKind proto.AgentKind,
	seq, nowMs int64,
) (TranslationResult, error) {
	kind := strings.ToLower(strings.TrimSpace(u.SessionUpdate))
	text := firstNonEmptyString(extractACPContentText(u.Content), u.Text, u.Message, u.Reason)

	var (
		evKind      proto.AgentEventKind
		turnState   proto.TurnState
		entryKind   EntryKind
		entryStatus EntryStatus
		title       string
		body        string
		toolName    string
	)

	switch kind {
	case "turn_start", "turn_started":
		evKind = proto.EventTurnWorking
		turnState = proto.TurnStateThinking
		entryKind = EntryTurnStart
		entryStatus = StatusRunning
		title = firstNonEmptyString(u.Title, "Turn started")
		body = text

	case "agent_thought_chunk", "thought", "thought_summary":
		evKind = proto.EventTurnWorking
		turnState = proto.TurnStateThinking
		entryKind = EntryThoughtSummary
		entryStatus = StatusRunning
		title = firstNonEmptyString(u.Title, "Thinking")
		body = text

	case "plan":
		evKind = proto.EventTurnWorking
		turnState = proto.TurnStateThinking
		entryKind = EntryThoughtSummary
		entryStatus = StatusRunning
		title = firstNonEmptyString(u.Title, "Plan")
		if len(u.Entries) > 0 {
			parts := make([]string, 0, len(u.Entries))
			for _, pe := range u.Entries {
				if c := strings.TrimSpace(pe.Content); c != "" {
					if st := strings.TrimSpace(pe.Status); st != "" {
						parts = append(parts, fmt.Sprintf("[%s] %s", st, c))
					} else {
						parts = append(parts, c)
					}
				}
			}
			body = strings.Join(parts, "; ")
		} else {
			body = text
		}

	case "agent_message_chunk", "message", "assistant_text":
		evKind = proto.EventTurnWorking
		turnState = proto.TurnStateThinking
		entryKind = EntryAssistantText
		entryStatus = StatusRunning
		title = firstNonEmptyString(u.Title, "Assistant")
		body = text

	case "tool_call":
		evKind = proto.EventTurnWorking
		turnState = proto.TurnStateToolRunning
		entryKind = EntryToolCall
		entryStatus = mapACPStatus(u.Status, StatusRunning)
		toolName = firstNonEmptyString(u.ToolName, mapACPToolKind(u.Kind), "tool")
		title = firstNonEmptyString(u.Title, "Tool call: "+toolName)
		body = firstNonEmptyString(extractACPRawCommand(u.RawInput, "", ""), text)

	case "tool_call_update", "tool_result":
		evKind = proto.EventTurnWorking
		turnState = proto.TurnStateToolRunning
		entryStatus = mapACPStatus(u.Status, StatusOK)
		if entryStatus == StatusRunning || entryStatus == StatusPending {
			entryKind = EntryToolCall
		} else {
			entryKind = EntryToolResult
		}
		toolName = firstNonEmptyString(u.ToolName, mapACPToolKind(u.Kind))
		title = firstNonEmptyString(u.Title, "Tool update")
		body = firstNonEmptyString(text, extractACPRawPreview(u.RawOutput), extractACPRawCommand(u.RawInput, "", ""))

	case "turn_completed", "turn_complete", "turn_stop", "completed":
		evKind = proto.EventTurnCompleted
		turnState = proto.TurnStateTurnDone
		entryKind = EntryTurnStop
		entryStatus = StatusOK
		if sr := strings.ToLower(strings.TrimSpace(u.StopReason)); sr == "cancelled" || sr == "refusal" {
			entryStatus = StatusDenied
		}
		title = firstNonEmptyString(u.Title, "Turn completed")
		body = firstNonEmptyString(text, u.StopReason)

	case "turn_failed", "error":
		evKind = proto.EventTurnFailed
		turnState = proto.TurnStateError
		entryKind = EntryError
		entryStatus = StatusError
		title = firstNonEmptyString(u.Title, "Turn failed")
		body = firstNonEmptyString(text, u.StopReason, "ACP turn failed")

	default:
		return TranslationResult{}, fmt.Errorf("%w: %q", ErrUnknownUpdateKind, RedactAndClamp(u.SessionUpdate, 64))
	}

	ev := &proto.AgentEvent{
		EventID:          newCanonicalEventID("acp"),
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
	return TranslationResult{
		Event:   ev,
		Entries: []StructuredEntry{entry},
	}, nil
}

func mapACPToolKind(kind string) string {
	switch strings.ToLower(strings.TrimSpace(kind)) {
	case "execute", "command", "bash", "shell":
		return "shell"
	case "edit", "write", "delete", "move":
		return "edit"
	case "read":
		return "read"
	case "search", "fetch":
		return "search"
	default:
		return strings.TrimSpace(kind)
	}
}

func mapACPStatus(raw string, fallback EntryStatus) EntryStatus {
	switch strings.ToLower(strings.TrimSpace(raw)) {
	case "":
		return fallback
	case "pending":
		return StatusPending
	case "in_progress", "running", "started":
		return StatusRunning
	case "completed", "ok", "success", "succeeded":
		return StatusOK
	case "denied", "rejected", "cancelled", "canceled":
		return StatusDenied
	case "failed", "error":
		return StatusError
	default:
		return fallback
	}
}

func extractACPContentText(raw json.RawMessage) string {
	trimmed := bytes.TrimSpace(raw)
	if len(trimmed) == 0 || bytes.Equal(trimmed, []byte("null")) {
		return ""
	}
	if trimmed[0] == '"' {
		var s string
		if json.Unmarshal(trimmed, &s) == nil {
			return s
		}
		return ""
	}
	if trimmed[0] == '{' {
		var blk acpContentBlock
		if json.Unmarshal(trimmed, &blk) == nil {
			if strings.TrimSpace(blk.Text) != "" {
				return blk.Text
			}
			if blk.Content != nil {
				return blk.Content.Text
			}
		}
		return ""
	}
	if trimmed[0] == '[' {
		var list []acpContentBlock
		if json.Unmarshal(trimmed, &list) == nil {
			parts := make([]string, 0, len(list))
			for _, blk := range list {
				if t := strings.TrimSpace(blk.Text); t != "" {
					parts = append(parts, t)
				} else if blk.Content != nil && strings.TrimSpace(blk.Content.Text) != "" {
					parts = append(parts, strings.TrimSpace(blk.Content.Text))
				}
			}
			return strings.Join(parts, " ")
		}
	}
	return ""
}

func extractACPRawCommand(rawInput json.RawMessage, title, reason string) string {
	if cmd := extractJSONFieldString(rawInput, "command", "cmd", "script", "path", "file_path", "query", "url"); cmd != "" {
		return cmd
	}
	if preview := extractACPRawPreview(rawInput); preview != "" {
		return preview
	}
	return firstNonEmptyString(title, reason)
}

func extractACPRawPreview(raw json.RawMessage) string {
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
	if s := extractJSONFieldString(trimmed, "stdout", "output", "text", "content", "stderr", "error", "message"); s != "" {
		return s
	}
	if len(trimmed) > MaxTranscriptFieldBytes {
		trimmed = trimmed[:MaxTranscriptFieldBytes]
	}
	return string(trimmed)
}

func extractJSONFieldString(raw json.RawMessage, keys ...string) string {
	trimmed := bytes.TrimSpace(raw)
	if len(trimmed) == 0 || trimmed[0] != '{' {
		return ""
	}
	var obj map[string]json.RawMessage
	if err := json.Unmarshal(trimmed, &obj); err != nil {
		return ""
	}
	for _, k := range keys {
		v, ok := obj[k]
		if !ok {
			continue
		}
		vt := bytes.TrimSpace(v)
		if len(vt) == 0 || bytes.Equal(vt, []byte("null")) {
			continue
		}
		if vt[0] == '"' {
			var s string
			if json.Unmarshal(vt, &s) == nil && strings.TrimSpace(s) != "" {
				return s
			}
		} else if vt[0] == '[' {
			var arr []string
			if json.Unmarshal(vt, &arr) == nil && len(arr) > 0 {
				return strings.Join(arr, " ")
			}
		}
	}
	return ""
}

func extractJSONFieldStrings(raw json.RawMessage, keys ...string) []string {
	trimmed := bytes.TrimSpace(raw)
	if len(trimmed) == 0 || trimmed[0] != '{' {
		return nil
	}
	var obj map[string]json.RawMessage
	if err := json.Unmarshal(trimmed, &obj); err != nil {
		return nil
	}
	var out []string
	for _, k := range keys {
		v, ok := obj[k]
		if !ok {
			continue
		}
		vt := bytes.TrimSpace(v)
		if len(vt) == 0 || bytes.Equal(vt, []byte("null")) {
			continue
		}
		if vt[0] == '"' {
			var s string
			if json.Unmarshal(vt, &s) == nil && strings.TrimSpace(s) != "" {
				out = append(out, s)
			}
		} else if vt[0] == '[' {
			var arr []string
			if json.Unmarshal(vt, &arr) == nil {
				for _, item := range arr {
					if strings.TrimSpace(item) != "" {
						out = append(out, item)
					}
				}
			}
		}
	}
	return out
}

func firstNonEmptyString(vals ...string) string {
	for _, v := range vals {
		if strings.TrimSpace(v) != "" {
			return v
		}
	}
	return ""
}
