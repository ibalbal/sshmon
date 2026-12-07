package main

import (
	"fmt"
	"strings"

	"sshmon/mesh/proto"
)

type skillCommandDoc struct {
	Command     string   `json:"command"`
	Summary     string   `json:"summary"`
	Flags       []string `json:"flags,omitempty"`
	SupportsOn  bool     `json:"supportsOn"`
	OfflineSafe bool     `json:"offlineSafe"`
}

func cliCommandCatalog() []skillCommandDoc {
	return []skillCommandDoc{
		{
			Command:     "airtty policy check <cmd>",
			Summary:     "Evaluate a shell or tool command against tiered auto-approval rules (Tier A/B/C) and airtty.yaml overlays.",
			Flags:       []string{"--tool <name>", "--path <target>", "--ws <id>", "--repo <dir>", "--preset balanced|strict", "--fail-on-escalate", "--on <node|auto>", "--json"},
			SupportsOn:  true,
			OfflineSafe: true,
		},
		{
			Command:     "airtty policy list",
			Summary:     "Show built-in policy tiers, effective airtty.yaml overlay rules, and risky rule findings.",
			Flags:       []string{"--repo <dir>", "--ws <id>", "--on <node|auto>", "--json"},
			SupportsOn:  true,
			OfflineSafe: true,
		},
		{
			Command:     "airtty autopilot plan <goal>",
			Summary:     "Generate a deterministic compact single-task or multi-module DAG plan card from a one-sentence goal.",
			Flags:       []string{"--repo <dir>", "--trust-file <path>", "--on <node|auto>", "--agent <kind>", "--max-retries <0-5>", "--max-minutes <1-1440>", "--auto-start-multi", "--yes", "--json"},
			SupportsOn:  true,
			OfflineSafe: true,
		},
		{
			Command:     "airtty autopilot validate --file <plan.json|->",
			Summary:     "Validate a RunPlan JSON document for duplicate IDs, missing dependencies, and DAG cycles.",
			Flags:       []string{"--file <path|->", "--on <node|auto>", "--json"},
			SupportsOn:  true,
			OfflineSafe: true,
		},
		{
			Command:     "airtty ws list",
			Summary:     "List Git worktrees via `git worktree list --porcelain -z` (space-safe).",
			Flags:       []string{"--repo <dir>", "--on <node|auto>", "--json"},
			SupportsOn:  true,
			OfflineSafe: true,
		},
		{
			Command:     "airtty ws check-config",
			Summary:     "Strictly parse <repo>/airtty.yaml, compute SHA-256, verify trust state, and scan risky rules.",
			Flags:       []string{"--repo <dir>", "--trust-file <path>", "--require-trusted", "--on <node|auto>", "--json"},
			SupportsOn:  true,
			OfflineSafe: true,
		},
		{
			Command:     "airtty ws trust",
			Summary:     "Validate and record (or --revoke) the SHA-256 hash of <repo>/airtty.yaml in the atomic 0600 trust store.",
			Flags:       []string{"--repo <dir>", "--trust-file <path>", "--revoke", "--on <node|auto>", "--json"},
			SupportsOn:  true,
			OfflineSafe: true,
		},
		{
			Command:     "airtty node list",
			Summary:     "List local and peer nodes with connection tier metadata from the local airtty-netd control API.",
			Flags:       []string{"--on <node|auto>", "--control-url <loopback-url>", "--control-sock <path>", "--control-token <tok>", "--json"},
			SupportsOn:  true,
			OfflineSafe: true,
		},
		{
			Command:     "airtty term list",
			Summary:     "List managed local PTY / agent sessions from airtty-netd (optionally filtered by --ws).",
			Flags:       []string{"--on <node|auto>", "--ws <id>", "--control-url <loopback-url>", "--control-sock <path>", "--control-token <tok>", "--json"},
			SupportsOn:  true,
			OfflineSafe: true,
		},
		{
			Command:     "airtty sftp status",
			Summary:     "Report SFTP bridge endpoints, resume staging support, and daemon connectivity.",
			Flags:       []string{"--on <node|auto>", "--control-url <loopback-url>", "--control-sock <path>", "--control-token <tok>", "--json"},
			SupportsOn:  true,
			OfflineSafe: true,
		},
		{
			Command:     "airtty skills get <cli|orchestration>",
			Summary:     "Print the embedded machine-readable tool manual for Planner Agents.",
			Flags:       []string{"--full", "--json"},
			SupportsOn:  false,
			OfflineSafe: true,
		},
	}
}

func renderSkillManual(topic string, full bool) (string, error) {
	switch strings.ToLower(strings.TrimSpace(topic)) {
	case "cli":
		var b strings.Builder
		fmt.Fprintf(&b, "# AirTTY CLI v1 Manual (protocolVersion=%s)\n\n", proto.AgentProtocolVersion)
		b.WriteString("## Global Conventions\n")
		b.WriteString("- Add `--json` to any command for compact single-line JSON: `{\"ok\":true,\"data\":...,\"protocolVersion\":\"1.0\"}` (on error: `{\"ok\":false,\"error\":{\"code\":\"...\",\"message\":\"...\"},\"protocolVersion\":\"1.0\"}`).\n")
		b.WriteString("- Use `--on <node|auto>` to target a specific node or let Autopilot pick (defaults to `local`).\n")
		b.WriteString("- Loopback daemon calls strictly set `http.Transport{Proxy: nil}` (N10) and never mutate proxy env vars.\n")
		b.WriteString("- Control flags/env: `--control-url` (`AIRTTY_CONTROL_URL`, strictly `127.0.0.1`/`[::1]`), `--control-sock` (`AIRTTY_CONTROL_SOCKET`), `--control-token` (`AIRTTY_CONTROL_TOKEN`).\n\n")
		b.WriteString("## Exit Codes\n")
		b.WriteString("- `0`: OK\n")
		b.WriteString("- `1`: Runtime, parse, or validation error\n")
		b.WriteString("- `2`: Invalid CLI usage or flags\n")
		b.WriteString("- `3`: Policy Tier C escalation (`--fail-on-escalate`) or untrusted/changed `airtty.yaml` (`--require-trusted`)\n")
		b.WriteString("- `4`: Explicit daemon control endpoint unreachable or HTTP error\n\n")
		b.WriteString("## Commands\n")
		for _, c := range cliCommandCatalog() {
			fmt.Fprintf(&b, "- `%s`: %s\n", c.Command, c.Summary)
			if full && len(c.Flags) > 0 {
				fmt.Fprintf(&b, "  - flags: `%s`\n", strings.Join(c.Flags, "`, `"))
			}
		}
		if full {
			b.WriteString("\n## Examples\n")
			b.WriteString("```sh\n")
			b.WriteString("airtty policy check \"git push --force origin main\" --fail-on-escalate --json\n")
			b.WriteString("airtty autopilot plan \"Update backend API and iOS UI\" --on auto --max-retries 3 --json\n")
			b.WriteString("airtty ws check-config --repo . --require-trusted --json\n")
			b.WriteString("airtty ws trust --repo . --json\n")
			b.WriteString("airtty ws list --repo . --json\n")
			b.WriteString("airtty node list --json\n")
			b.WriteString("airtty term list --on local --json\n")
			b.WriteString("airtty sftp status --on auto --json\n")
			b.WriteString("```\n")
		}
		return b.String(), nil

	case "orchestration":
		var b strings.Builder
		fmt.Fprintf(&b, "# AirTTY Autopilot Lite Orchestration Guide (protocolVersion=%s)\n\n", proto.AgentProtocolVersion)
		b.WriteString("1. Run `airtty ws check-config --repo <dir> --json` before touching hooks or auto-approval rules.\n")
		b.WriteString("2. Run `airtty autopilot plan \"<goal>\" --on <node|auto> --json` to generate a single-task fast path or compact multi-module DAG plan card.\n")
		b.WriteString("3. Validate edited plans with `airtty autopilot validate --file plan.json --json` (rejects cycles, duplicate IDs, missing dependencies).\n")
		b.WriteString("4. Multi-module plans require explicit approval unless `autopilot.autoStartMulti: true` in trusted `airtty.yaml`.\n")
		b.WriteString("5. All upstream handoffs (`UpstreamHandoff`) and self-heal retry tails are automatically scrubbed via `proto.RedactPreview`.\n")
		b.WriteString("6. Built-in Tier C rules (`git push`, destructive `rm`, deployments, secrets) can never be weakened by `airtty.yaml`; `preset: yolo` is rejected fail-closed.\n")
		if full {
			b.WriteString("\n## Retry & Timeout Guardrails\n")
			b.WriteString("- `maxRetries`: default `3`, hard cap `5`.\n")
			b.WriteString("- `maxRunMinutes`: default `45`, hard cap `1440`.\n")
			b.WriteString("- Exhausted retries transition to `needs_attention` and emit an `AUTOPILOT_SUMMARY` push body with zero source code.\n")
		}
		return b.String(), nil

	default:
		return "", fmt.Errorf("unknown skills topic %q (available: cli, orchestration)", topic)
	}
}
