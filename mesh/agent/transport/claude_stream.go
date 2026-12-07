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

// Private Claude Code `stream-json` NDJSON wire structs (read-only, isolated per N7).
// Vendor metadata such as session_id, uuid, usage, total_cost_usd, apiKeySource,
// and permissionMode are intentionally omitted so they never leak upward.
type claudeStreamRecord struct {
	Type    string               `json:"type"`
	Subtype string               `json:"subtype,omitempty"`
	Message *claudeStreamMessage `json:"message,omitempty"`
	Name    string               `json:"name,omitempty"`
	Tool    string               `json:"tool_name,omitempty"`
	Input   json.RawMessage      `json:"input,omitempty"`
	Content json.RawMessage      `json:"content,omitempty"`
	Text    string               `json:"text,omitempty"`
	Result  string               `json:"result,omitempty"`
	IsError bool                 `json:"is_error,omitempty"`
	Error   string               `json:"error,omitempty"`
}

type claudeStreamMessage struct {
	Role    string               `json:"role,omitempty"`
	Content []claudeContentBlock `json:"content"`
}

type claudeContentBlock struct {
	Type     string          `json:"type"`
	Text     string          `json:"text,omitempty"`
	Thinking string          `json:"thinking,omitempty"`
	Name     string          `json:"name,omitempty"`
	Input    json.RawMessage `json:"input,omitempty"`
	Content  json.RawMessage `json:"content,omitempty"`
	IsError  bool            `json:"is_error,omitempty"`
}

// ParseClaudeStreamLine parses one <= 1 MiB read-only NDJSON line produced by
// `claude --print --output-format stream-json` into canonical AirTTY structures.
// Because stream-json is observational, events are tagged IntegrationAdapterL2
// and never emit blocking approval requests.
func ParseClaudeStreamLine(line []byte, sctx SessionContext, seq int64) (TranslationResult, error) {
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
	var rec claudeStreamRecord
	if err := decodeSingleJSONObject(trimmed, &rec); err != nil {
		return TranslationResult{}, err
	}
	recType := strings.ToLower(strings.TrimSpace(rec.Type))
	if recType == "" {
		return TranslationResult{}, fmt.Errorf("%w: missing stream-json type", ErrInvalidParams)
	}

	nowMs := sctx.effectiveNowMs()
	agentKind := sctx.effectiveAgentKind(proto.AgentKindClaude)
	adapterID := sctx.effectiveAdapterID("claude")
	nodeID := RedactAndClamp(sctx.NodeID, MaxTranscriptIDBytes)
	wsID := RedactAndClamp(sctx.WorkspaceID, MaxTranscriptIDBytes)

	switch recType {
	case "system":
		sub := strings.ToLower(strings.TrimSpace(rec.Subtype))
		evKind := proto.EventTurnWorking
		turnState := proto.TurnStateThinking
		entryKind := EntryThoughtSummary
		title := "System status"
		body := firstNonEmptyString(rec.Text, extractACPContentText(rec.Content), sub, "system event")
		if sub == "" || sub == "init" {
			evKind = proto.EventSessionStarted
			turnState = proto.TurnStateIdle
			entryKind = EntryTurnStart
			title = "Session started"
			if body == "" || body == "init" {
				body = "Claude stream session initialized"
			}
		}
		ev := &proto.AgentEvent{
			EventID:          newCanonicalEventID("csj"),
			SessionID:        sid,
			WorkspaceID:      wsID,
			NodeID:           nodeID,
			Seq:              seq,
			Kind:             evKind,
			AgentKind:        agentKind,
			Source:           proto.IntegrationAdapterL2,
			TurnState:        turnState,
			SummaryRedacted:  proto.RedactPreview(body, proto.DefaultMaxSummaryRunes),
			OccurredAtUnixMs: nowMs,
		}
		entry := SanitizeEntry(StructuredEntry{
			Seq:              seq,
			SessionID:        sid,
			NodeID:           nodeID,
			AdapterID:        adapterID,
			Kind:             entryKind,
			Title:            title,
			BodyRedacted:     body,
			Status:           StatusRunning,
			OccurredAtUnixMs: nowMs,
		})
		return TranslationResult{Event: ev, Entries: []StructuredEntry{entry}}, nil

	case "assistant":
		if rec.Message == nil || len(rec.Message.Content) == 0 {
			if strings.TrimSpace(rec.Text) == "" {
				return TranslationResult{}, fmt.Errorf("%w: assistant record missing message.content", ErrInvalidParams)
			}
			entry := SanitizeEntry(StructuredEntry{
				Seq:              seq,
				SessionID:        sid,
				NodeID:           nodeID,
				AdapterID:        adapterID,
				Kind:             EntryAssistantText,
				Title:            "Assistant",
				BodyRedacted:     rec.Text,
				Status:           StatusRunning,
				OccurredAtUnixMs: nowMs,
			})
			ev := &proto.AgentEvent{
				EventID:          newCanonicalEventID("csj"),
				SessionID:        sid,
				WorkspaceID:      wsID,
				NodeID:           nodeID,
				Seq:              seq,
				Kind:             proto.EventTurnWorking,
				AgentKind:        agentKind,
				Source:           proto.IntegrationAdapterL2,
				TurnState:        proto.TurnStateThinking,
				SummaryRedacted:  proto.RedactPreview(rec.Text, proto.DefaultMaxSummaryRunes),
				OccurredAtUnixMs: nowMs,
			}
			return TranslationResult{Event: ev, Entries: []StructuredEntry{entry}}, nil
		}

		entries := make([]StructuredEntry, 0, len(rec.Message.Content))
		hasToolUse := false
		summaryRaw := ""
		for _, blk := range rec.Message.Content {
			bt := strings.ToLower(strings.TrimSpace(blk.Type))
			switch bt {
			case "thinking":
				text := firstNonEmptyString(blk.Thinking, blk.Text)
				if summaryRaw == "" {
					summaryRaw = text
				}
				entries = append(entries, SanitizeEntry(StructuredEntry{
					Seq:              seq,
					SessionID:        sid,
					NodeID:           nodeID,
					AdapterID:        adapterID,
					Kind:             EntryThoughtSummary,
					Title:            "Thinking",
					BodyRedacted:     text,
					Status:           StatusRunning,
					OccurredAtUnixMs: nowMs,
				}))
			case "text":
				if summaryRaw == "" {
					summaryRaw = blk.Text
				}
				entries = append(entries, SanitizeEntry(StructuredEntry{
					Seq:              seq,
					SessionID:        sid,
					NodeID:           nodeID,
					AdapterID:        adapterID,
					Kind:             EntryAssistantText,
					Title:            "Assistant",
					BodyRedacted:     blk.Text,
					Status:           StatusRunning,
					OccurredAtUnixMs: nowMs,
				}))
			case "tool_use":
				hasToolUse = true
				tool := strings.TrimSpace(blk.Name)
				if tool == "" {
					return TranslationResult{}, fmt.Errorf("%w: tool_use block missing name", ErrInvalidParams)
				}
				body := extractACPRawCommand(blk.Input, "", "")
				if summaryRaw == "" {
					summaryRaw = firstNonEmptyString(body, tool)
				}
				entries = append(entries, SanitizeEntry(StructuredEntry{
					Seq:              seq,
					SessionID:        sid,
					NodeID:           nodeID,
					AdapterID:        adapterID,
					Kind:             EntryToolCall,
					Title:            "Tool call: " + tool,
					BodyRedacted:     body,
					ToolName:         tool,
					Status:           StatusRunning,
					OccurredAtUnixMs: nowMs,
				}))
			case "tool_result":
				st := StatusOK
				if blk.IsError {
					st = StatusError
				}
				body := extractACPContentText(blk.Content)
				if body == "" {
					body = extractACPRawPreview(blk.Content)
				}
				if summaryRaw == "" {
					summaryRaw = body
				}
				entries = append(entries, SanitizeEntry(StructuredEntry{
					Seq:              seq,
					SessionID:        sid,
					NodeID:           nodeID,
					AdapterID:        adapterID,
					Kind:             EntryToolResult,
					Title:            "Tool result",
					BodyRedacted:     body,
					ToolName:         blk.Name,
					Status:           st,
					OccurredAtUnixMs: nowMs,
				}))
			default:
				return TranslationResult{}, fmt.Errorf("%w: assistant block type %q", ErrUnknownUpdateKind, RedactAndClamp(blk.Type, 64))
			}
		}
		turnState := proto.TurnStateThinking
		if hasToolUse {
			turnState = proto.TurnStateToolRunning
		}
		ev := &proto.AgentEvent{
			EventID:          newCanonicalEventID("csj"),
			SessionID:        sid,
			WorkspaceID:      wsID,
			NodeID:           nodeID,
			Seq:              seq,
			Kind:             proto.EventTurnWorking,
			AgentKind:        agentKind,
			Source:           proto.IntegrationAdapterL2,
			TurnState:        turnState,
			SummaryRedacted:  proto.RedactPreview(firstNonEmptyString(summaryRaw, "Assistant update"), proto.DefaultMaxSummaryRunes),
			OccurredAtUnixMs: nowMs,
		}
		return TranslationResult{Event: ev, Entries: entries}, nil

	case "tool_use":
		tool := firstNonEmptyString(rec.Name, rec.Tool)
		if tool == "" {
			return TranslationResult{}, fmt.Errorf("%w: tool_use requires name", ErrInvalidParams)
		}
		body := firstNonEmptyString(extractACPRawCommand(rec.Input, "", ""), rec.Text)
		ev := &proto.AgentEvent{
			EventID:          newCanonicalEventID("csj"),
			SessionID:        sid,
			WorkspaceID:      wsID,
			NodeID:           nodeID,
			Seq:              seq,
			Kind:             proto.EventTurnWorking,
			AgentKind:        agentKind,
			Source:           proto.IntegrationAdapterL2,
			TurnState:        proto.TurnStateToolRunning,
			SummaryRedacted:  proto.RedactPreview(firstNonEmptyString(body, tool), proto.DefaultMaxSummaryRunes),
			OccurredAtUnixMs: nowMs,
		}
		entry := SanitizeEntry(StructuredEntry{
			Seq:              seq,
			SessionID:        sid,
			NodeID:           nodeID,
			AdapterID:        adapterID,
			Kind:             EntryToolCall,
			Title:            "Tool call: " + tool,
			BodyRedacted:     body,
			ToolName:         tool,
			Status:           StatusRunning,
			OccurredAtUnixMs: nowMs,
		})
		return TranslationResult{Event: ev, Entries: []StructuredEntry{entry}}, nil

	case "tool_result":
		st := StatusOK
		if rec.IsError {
			st = StatusError
		}
		tool := firstNonEmptyString(rec.Tool, rec.Name)
		body := firstNonEmptyString(extractACPContentText(rec.Content), extractACPRawPreview(rec.Content), rec.Text, rec.Error)
		ev := &proto.AgentEvent{
			EventID:          newCanonicalEventID("csj"),
			SessionID:        sid,
			WorkspaceID:      wsID,
			NodeID:           nodeID,
			Seq:              seq,
			Kind:             proto.EventTurnWorking,
			AgentKind:        agentKind,
			Source:           proto.IntegrationAdapterL2,
			TurnState:        proto.TurnStateToolRunning,
			SummaryRedacted:  proto.RedactPreview(firstNonEmptyString(body, "Tool result"), proto.DefaultMaxSummaryRunes),
			OccurredAtUnixMs: nowMs,
		}
		entry := SanitizeEntry(StructuredEntry{
			Seq:              seq,
			SessionID:        sid,
			NodeID:           nodeID,
			AdapterID:        adapterID,
			Kind:             EntryToolResult,
			Title:            "Tool result",
			BodyRedacted:     body,
			ToolName:         tool,
			Status:           st,
			OccurredAtUnixMs: nowMs,
		})
		return TranslationResult{Event: ev, Entries: []StructuredEntry{entry}}, nil

	case "result":
		sub := strings.ToLower(strings.TrimSpace(rec.Subtype))
		isErr := rec.IsError || strings.HasPrefix(sub, "error")
		body := firstNonEmptyString(rec.Result, rec.Error, rec.Text, sub)
		evKind := proto.EventTurnCompleted
		turnState := proto.TurnStateTurnDone
		entryKind := EntryTurnStop
		entryStatus := StatusOK
		title := "Turn completed"
		if isErr {
			evKind = proto.EventTurnFailed
			turnState = proto.TurnStateError
			entryKind = EntryError
			entryStatus = StatusError
			title = "Turn failed"
			if body == "" {
				body = "Claude stream reported error result"
			}
		}
		ev := &proto.AgentEvent{
			EventID:          newCanonicalEventID("csj"),
			SessionID:        sid,
			WorkspaceID:      wsID,
			NodeID:           nodeID,
			Seq:              seq,
			Kind:             evKind,
			AgentKind:        agentKind,
			Source:           proto.IntegrationAdapterL2,
			TurnState:        turnState,
			SummaryRedacted:  proto.RedactPreview(firstNonEmptyString(body, title), proto.DefaultMaxSummaryRunes),
			OccurredAtUnixMs: nowMs,
		}
		entry := SanitizeEntry(StructuredEntry{
			Seq:              seq,
			SessionID:        sid,
			NodeID:           nodeID,
			AdapterID:        adapterID,
			Kind:             entryKind,
			Title:            title,
			BodyRedacted:     body,
			Status:           entryStatus,
			OccurredAtUnixMs: nowMs,
		})
		return TranslationResult{Event: ev, Entries: []StructuredEntry{entry}}, nil

	default:
		return TranslationResult{}, fmt.Errorf("%w: %q", ErrUnknownMethod, RedactAndClamp(rec.Type, 64))
	}
}

// ParseClaudeStream parses read-only NDJSON lines from r enforcing <= 1 MiB per line.
func ParseClaudeStream(r io.Reader, sctx SessionContext) ([]TranslationResult, error) {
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
		res, perr := ParseClaudeStreamLine(line, sctx, seq)
		if perr != nil {
			return nil, fmt.Errorf("line %d: %w", seq, perr)
		}
		out = append(out, res)
	}
}
