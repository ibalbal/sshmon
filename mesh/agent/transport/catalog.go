package transport

import (
	"context"
	"fmt"
	"strings"

	"sshmon/mesh/agent"
	"sshmon/mesh/proto"
)

// TransportCapability describes an optional structured stdio transport offered by
// an official vendor CLI alongside the default PTY + hook mode.
type TransportCapability struct {
	AdapterID                 string   `json:"adapterId"`
	Transport                 string   `json:"transport"`
	Command                   []string `json:"command"`
	Available                 bool     `json:"available"`
	ReadOnlyTimelineSupported bool     `json:"readOnlyTimelineSupported"`
	BlockingApprovalSupported bool     `json:"blockingApprovalSupported"`
	Notes                     string   `json:"notes"`
}

type transportSpec struct {
	adapterID string
	binary    string
	transport string
	command   []string
	probeArgs []string
	readOnly  bool
	blocking  bool
	baseNote  string
}

var builtinTransportSpecs = []transportSpec{
	{
		adapterID: "agy",
		binary:    "agy",
		transport: TransportACP,
		command:   []string{"agy", "acp"},
		probeArgs: []string{"--version"},
		readOnly:  true,
		blocking:  true,
		baseNote:  "Official Antigravity CLI stdio ACP (JSON-RPC 2.0); opt-in alongside pty_hook.",
	},
	{
		adapterID: "gemini",
		binary:    "gemini",
		transport: TransportACP,
		command:   []string{"gemini", "--acp"},
		probeArgs: []string{"--version"},
		readOnly:  true,
		blocking:  true,
		baseNote:  "Official Gemini CLI stdio ACP (JSON-RPC 2.0); opt-in alongside pty_hook.",
	},
	{
		adapterID: "opencode",
		binary:    "opencode",
		transport: TransportACP,
		command:   []string{"opencode", "acp"},
		probeArgs: []string{"--version"},
		readOnly:  true,
		blocking:  true,
		baseNote:  "Official OpenCode CLI stdio ACP (JSON-RPC 2.0); opt-in alongside pty_hook.",
	},
	{
		adapterID: "codex",
		binary:    "codex",
		transport: TransportCodexAppServer,
		command:   []string{"codex", "app-server"},
		probeArgs: []string{"--version"},
		readOnly:  true,
		blocking:  true,
		baseNote:  "Official Codex app-server stdio JSON-RPC 2.0; opt-in alongside pty_hook.",
	},
	{
		adapterID: "claude",
		binary:    "claude",
		transport: TransportClaudeStreamJSON,
		command:   []string{"claude", "--print", "--output-format", "stream-json"},
		probeArgs: []string{"--version"},
		readOnly:  true,
		blocking:  false,
		baseNote:  "Read-only NDJSON timeline stream; blocking approvals use L1 hook bridge.",
	},
}

// UnavailableCatalog returns read-only transport descriptors marked unavailable
// without looking up PATH or spawning any subprocess (used in SandboxInProcess / MAS mode).
func UnavailableCatalog(reason string) []TransportCapability {
	cleanReason := proto.RedactPreview(strings.TrimSpace(reason), 200)
	if cleanReason == "" {
		cleanReason = "structured transport probing disabled"
	}
	out := make([]TransportCapability, 0, len(builtinTransportSpecs))
	for _, spec := range builtinTransportSpecs {
		cmdCopy := append([]string{}, spec.command...)
		out = append(out, TransportCapability{
			AdapterID:                 spec.adapterID,
			Transport:                 spec.transport,
			Command:                   cmdCopy,
			Available:                 false,
			ReadOnlyTimelineSupported: spec.readOnly,
			BlockingApprovalSupported: spec.blocking,
			Notes:                     cleanReason,
		})
	}
	return out
}

// CatalogTransports probes the local host via runner (defaulting to agent.ExecRunner
// when nil) and returns deterministic capability descriptors for all official M5 transports.
func CatalogTransports(ctx context.Context, runner agent.CommandRunner) []TransportCapability {
	if runner == nil {
		runner = agent.ExecRunner{}
	}
	if ctx == nil {
		ctx = context.Background()
	}
	out := make([]TransportCapability, 0, len(builtinTransportSpecs))
	for _, spec := range builtinTransportSpecs {
		cmdCopy := append([]string{}, spec.command...)
		capEntry := TransportCapability{
			AdapterID:                 spec.adapterID,
			Transport:                 spec.transport,
			Command:                   cmdCopy,
			Available:                 false,
			ReadOnlyTimelineSupported: spec.readOnly,
			BlockingApprovalSupported: spec.blocking,
			Notes:                     spec.baseNote,
		}
		binPath, err := runner.LookPath(spec.binary)
		if err != nil || strings.TrimSpace(binPath) == "" {
			capEntry.Notes = fmt.Sprintf("binary %q not found on PATH", spec.binary)
			out = append(out, capEntry)
			continue
		}
		stdout, stderr, runErr := runner.Run(ctx, binPath, spec.probeArgs...)
		combined := strings.TrimSpace(string(stdout))
		if combined == "" {
			combined = strings.TrimSpace(string(stderr))
		}
		if runErr != nil {
			capEntry.Notes = proto.RedactPreview(fmt.Sprintf("probe failed for %s: %v", spec.binary, runErr), 200)
			out = append(out, capEntry)
			continue
		}
		capEntry.Available = true
		if combined != "" {
			firstLine, _, _ := strings.Cut(combined, "\n")
			capEntry.Notes = proto.RedactPreview(spec.baseNote+" Detected: "+strings.TrimSpace(firstLine), 240)
		}
		out = append(out, capEntry)
	}
	return out
}
