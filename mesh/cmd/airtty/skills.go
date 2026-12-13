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
			Command:     "airtty diff summary",
			Summary:     "Summarize staged or unstaged Git diff stats with binary/large-file (>800 lines) collapse flags.",
			Flags:       []string{"--repo <path>", "--ws <id>", "--base <ref>", "--staged", "--control-url <loopback-url>", "--control-socket <path>", "--control-token <tok>", "--on <node|auto>", "--json"},
			SupportsOn:  true,
			OfflineSafe: true,
		},
		{
			Command:     "airtty diff comments",
			Summary:     "List or add (--add) line-anchored diff review comments partitioned by workspace id.",
			Flags:       []string{"--ws <id>", "--file <path>", "--status open|sent_to_agent|resolved|all", "--store <path>", "--add", "--line <n>", "--end-line <n>", "--side old|new", "--anchor <text>", "--body <text>", "--control-url <loopback-url>", "--control-socket <path>", "--control-token <tok>", "--json"},
			SupportsOn:  true,
			OfflineSafe: true,
		},
		{
			Command:     "airtty diff reply",
			Summary:     "Append an agent or user reply to a diff review comment thread (optionally --resolve).",
			Flags:       []string{"--ws <id>", "--comment <id>", "--body <text>", "--author agent|user", "--resolve", "--store <path>", "--control-url <loopback-url>", "--control-socket <path>", "--control-token <tok>", "--json"},
			SupportsOn:  true,
			OfflineSafe: true,
		},
		{
			Command:     "airtty ws handoff",
			Summary:     "Prepare a secret-free Git hot-handoff package (temp branch, bounded patch <= 2 MiB, status, allowlisted env keys only) for a remote node.",
			Flags:       []string{"--on <node>", "--repo <path>", "--ws <id>", "--branch <ref>", "--summary <text>", "--env-hints <k1,k2>", "--suspend", "--json"},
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
			Command:     "airtty node score",
			Summary:     "Score and rank candidate nodes using NodeDispatchScore (0..100), hard safety gates, and optional --gpu reweighting.",
			Flags:       []string{"--gpu", "--candidates <file.json>", "--control-url <loopback-url>", "--control-sock <path>", "--control-token <tok>", "--json"},
			SupportsOn:  true,
			OfflineSafe: true,
		},
		{
			Command:     "airtty run <create|status|cancel>",
			Summary:     "Create, inspect, or cancel a cross-machine DAG/autopilot/race run (supports --file run.yaml or JSON).",
			Flags:       []string{"--strategy autopilot|dag|race", "--file <run.yaml|json|->", "--goal <text>", "--run <id>", "--gpu", "--on <node|auto>", "--max-retries <0-5>", "--max-minutes <1-1440>", "--store <path>", "--json"},
			SupportsOn:  true,
			OfflineSafe: true,
		},
		{
			Command:     "airtty dispatch <create|list|done>",
			Summary:     "Dispatch, list, or complete cross-machine DAG nodes with dependency edges and parent-child worktree lineage.",
			Flags:       []string{"--run <id>", "--node <id>", "--on <node|auto>", "--agent <kind>", "--depends-on <a,b>", "--prompt <text>", "--ws <id>", "--parent-ws <id>", "--status passed|failed|needs_attention", "--summary <text>", "--diff-stat <text>", "--files <a,b>", "--error <text>", "--store <path>", "--json"},
			SupportsOn:  true,
			OfflineSafe: true,
		},
		{
			Command:     "airtty ask",
			Summary:     "Open a fail-closed DecisionGate (default 30m TTL) requiring Ed25519 approval before downstream DAG nodes continue.",
			Flags:       []string{"--run <id>", "--gate <question>", "--node <id>", "--options <a,b>", "--context <text>", "--timeout <30m>", "--store <path>", "--json"},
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
		fmt.Fprintf(&b, "# AirTTY CLI v1 Manual (protocolVersion=%s)\n\n", proto.ControlProtocolVersion)
		b.WriteString("## Global Conventions\n")
		b.WriteString("- Add `--json` to any command for compact single-line JSON: `{\"ok\":true,\"data\":...,\"protocolVersion\":\"1.0\"}` (on error: `{\"ok\":false,\"error\":{\"code\":\"...\",\"message\":\"...\"},\"protocolVersion\":\"1.0\"}`).\n")
		b.WriteString("- Use `--on <node|auto>` to target a specific node or let Autopilot pick (defaults to `local`).\n")
		b.WriteString("- Loopback daemon calls strictly set `http.Transport{Proxy: nil}` (N10) and never mutate proxy env vars.\n")
		b.WriteString("- Control flags/env: `--control-url` (`AIRTTY_CONTROL_URL`, strictly `127.0.0.1`/`[::1]`), `--control-sock`/`--control-socket` (`AIRTTY_CONTROL_SOCKET`), `--control-token` (`AIRTTY_CONTROL_TOKEN`).\n")
		b.WriteString("- Built-in Tier-1 Agent Adapters (`claude|codex|gemini|agy|opencode`): command-hook adapters (`claude`, `codex`, `gemini`, `agy`) route via `airtty-hook-bridge --adapter <id>` (fail-closed exit `2`); `opencode` uses loopback HTTP/SSE (`GET /global/event` + `POST /permission/:requestID/reply`).\n\n")
		b.WriteString("## Exit Codes\n")
		b.WriteString("- `0`: OK\n")
		b.WriteString("- `1`: Runtime, parse, or validation error\n")
		b.WriteString("- `2`: Invalid CLI usage or flags\n")
		b.WriteString("- `3`: Policy Tier C escalation (`--fail-on-escalate`) or untrusted/changed `airtty.yaml` (`--require-trusted`)\n")
		b.WriteString("- `4`: Explicit daemon control endpoint unreachable or HTTP error\n")
		b.WriteString("- `5` Upgrade required. Update the CLI or the daemon named in the error before retrying.\n\n")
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
			b.WriteString("airtty diff summary --repo . --base main --json\n")
			b.WriteString("airtty diff comments --ws ws-1 --status open --json\n")
			b.WriteString("airtty diff comments --ws ws-1 --add --file main.go --line 12 --side new --body \"Handle error\" --json\n")
			b.WriteString("airtty diff reply --ws ws-1 --comment cmt-1 --author agent --body \"Fixed\" --resolve --json\n")
			b.WriteString("airtty node list --json\n")
			b.WriteString("airtty node score --gpu --json\n")
			b.WriteString("airtty run create --strategy dag --file run.yaml --json\n")
			b.WriteString("airtty run status --run run-1 --json\n")
			b.WriteString("airtty run cancel --run run-1 --json\n")
			b.WriteString("airtty dispatch create --run run-1 --node api --on auto --depends-on plan --json\n")
			b.WriteString("airtty dispatch done --run run-1 --node api --status passed --summary \"tests green\" --json\n")
			b.WriteString("airtty ask --run run-1 --node release --gate \"Promote to staging?\" --timeout 30m --json\n")
			b.WriteString("airtty ws handoff --on dev-linux-01 --repo . --suspend --json\n")
			b.WriteString("airtty term list --on local --json\n")
			b.WriteString("airtty sftp status --on auto --json\n")
			b.WriteString("```\n")
		}
		return b.String(), nil

	case "orchestration":
		var b strings.Builder
		fmt.Fprintf(&b, "# AirTTY Cross-Machine Orchestration & CLI v2 Guide (protocolVersion=%s)\n\n", proto.ControlProtocolVersion)
		b.WriteString("1. Run `airtty ws check-config --repo <dir> --json` before touching hooks or auto-approval rules.\n")
		b.WriteString("2. Rank eligible nodes with `airtty node score [--gpu] --json` (`0.30*(1-cpu)+0.30*mem+0.20*disk+0.10*gpu+0.10*latency`; `--gpu` shifts GPU weight to `0.50`, hard gates block offline / `<2 GiB` disk / `<512 MiB` RAM / `cpu >= 0.98` / missing GPU).\n")
		b.WriteString("3. Run `airtty autopilot plan \"<goal>\" --on <node|auto> --json` or `airtty run create --strategy autopilot|dag|race [--file run.yaml] --json` to create a validated acyclic DAG run.\n")
		b.WriteString("4. Validate edited plans with `airtty autopilot validate --file plan.json --json` (rejects cycles, duplicate IDs, missing dependencies).\n")
		b.WriteString("5. Dispatch and complete nodes across nodes with `airtty dispatch create|list|done --run <id> [--on <node|auto>] [--depends-on a,b] --json` (records parent-child `WorktreeLineageEntry`).\n")
		b.WriteString("6. Insert human checkpoints via `airtty ask --run <id> --gate \"<question>\" [--timeout 30m] --json`; gates fail closed to `expired` and require Ed25519 signatures (`airtty-gate-v1:\\n<id>\\n<true|false>\\n<option>\\n<nonce>\\n<tsMs>`) on remote mobile approval.\n")
		b.WriteString("7. Hand off long-running (`>= 30m`) or low-battery (`< 20%` unplugged) local Mac sessions with `airtty ws handoff --on <node> [--repo <path>] [--suspend] --json` (creates `airtty/handoff-*` ref, bounded diff `<= 2 MiB`, allowlisted non-secret env key names ONLY — zero secret values).\n")
		b.WriteString("8. Read-only AIOps bots default `autoTriggerEnabled: false`, require explicit locally signed `NodeSelfPolicy.allowReadOnlyTriageAgent: true`, enforce `30m` cooldown + `(nodeId, metricKind, incidentId)` dedup + strict read-only command whitelist (`ps`/`top`/`free`/`df`/`du`/`ss`/`journalctl -n <=200`/`docker ps`/`docker logs --tail <=200`/`dmesg -T`/`systemctl status`/`nvidia-smi`), and NEVER execute remediation commands without Ed25519 approval.\n")
		b.WriteString("9. Built-in Tier C rules (`git push`, destructive `rm`, deployments, secrets) can never be weakened by `airtty.yaml`; `preset: yolo` is rejected fail-closed.\n")
		b.WriteString("10. Supported Tier-1 adapters: `claude`, `codex`, `gemini`, `agy`, `opencode` (with automatic L1 -> L2 -> L3 fallback). Review diff notes via `airtty diff summary|comments|reply --json`.\n")
		if full {
			b.WriteString("\n## Guardrails & Wire Contract\n")
			b.WriteString("- `maxRetries`: default `3`, hard cap `5`.\n")
			b.WriteString("- `maxRunMinutes`: default `45`, hard cap `1440`.\n")
			b.WriteString("- `DecisionGate`: default `timeoutSec = 1800` (30m), atomic CAS returns `409` on double-decide and `410` on expiry.\n")
			b.WriteString("- `AIOps`: `triageCooldownSec = 1800`, `dailyBudget = 10`, `maxToolRounds <= 8`, `maxDurationSec <= 90`, `SOUL.md`/`MEMORY.md <= 64 KiB` (`O_NOFOLLOW`).\n")
			b.WriteString("- All loopback daemon IPC uses `http.Transport{Proxy: nil}` (N10) and emits compact single-line JSON envelopes.\n")
			b.WriteString("- Exhausted retries transition to `needs_attention` and emit an `AUTOPILOT_SUMMARY` push body with zero source code.\n")
		}
		return b.String(), nil

	default:
		return "", fmt.Errorf("unknown skills topic %q (available: cli, orchestration)", topic)
	}
}
