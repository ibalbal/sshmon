package agent

import (
	"fmt"
	"path"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"unicode"

	"sshmon/mesh/proto"
)

// PolicyVerdict is the deterministic evaluation output of PolicyEngine.
type PolicyVerdict struct {
	Tier      proto.PolicyTier `json:"tier"`
	RiskLevel proto.RiskLevel  `json:"riskLevel"`
	RuleID    string           `json:"ruleId"`
	AllowAuto bool             `json:"allowAuto"`
	Reason    string           `json:"reason"`
}

// Policy preset constants for WorkspacePolicyRules.Preset.
const (
	PolicyPresetBalanced   = "balanced"
	PolicyPresetAutonomous = "autonomous"
	PolicyPresetStrict     = "strict"
)

// IsValidPolicyPreset reports whether preset is empty (meaning default balanced)
// or one of the canonical presets: "balanced", "autonomous", or "strict".
// Unrecognized values (such as "yolo") are rejected fail-closed.
func IsValidPolicyPreset(preset string) bool {
	switch strings.ToLower(strings.TrimSpace(preset)) {
	case "", PolicyPresetBalanced, PolicyPresetAutonomous, PolicyPresetStrict:
		return true
	default:
		return false
	}
}

// WorkspacePolicyRules represents optional per-workspace policy overlays
// (e.g. parsed from airtty.yaml autoApproval). Hardcoded Tier C blocks can
// NEVER be weakened or bypassed by these rules, even under the "autonomous" preset.
type WorkspacePolicyRules struct {
	Preset         string   `json:"preset,omitempty"` // balanced (default) | autonomous | strict
	Allow          []string `json:"allow,omitempty"`
	Ask            []string `json:"ask,omitempty"`
	AlwaysEscalate []string `json:"alwaysEscalate,omitempty"`
}

// Clone returns a deep copy of r (or nil when r == nil).
func (r *WorkspacePolicyRules) Clone() *WorkspacePolicyRules {
	if r == nil {
		return nil
	}
	cp := &WorkspacePolicyRules{Preset: r.Preset}
	if len(r.Allow) > 0 {
		cp.Allow = append([]string(nil), r.Allow...)
	}
	if len(r.Ask) > 0 {
		cp.Ask = append([]string(nil), r.Ask...)
	}
	if len(r.AlwaysEscalate) > 0 {
		cp.AlwaysEscalate = append([]string(nil), r.AlwaysEscalate...)
	}
	return cp
}

// WorkspaceGrant is an in-memory per-workspace "always allow" grant recorded
// when a user approves a Tier B action with scope=workspace. Grants never
// override hardcoded Tier C rules or AlwaysEscalate rules.
type WorkspaceGrant struct {
	GrantID        string `json:"grantId"`
	WorkspaceID    string `json:"workspaceId"`
	ToolPattern    string `json:"toolPattern"`
	CommandPattern string `json:"commandPattern,omitempty"`
	LiteralTool    bool   `json:"literalTool,omitempty"`
	LiteralCommand bool   `json:"literalCommand,omitempty"`
	MatchCommand   bool   `json:"matchCommand,omitempty"`
}

// PolicyEngine implements the tiered auto-approval strategy (Master Plan N8).
type PolicyEngine struct {
	mu      sync.RWMutex
	grants  map[string][]WorkspaceGrant
	nextSeq uint64
}

// NewPolicyEngine creates a new thread-safe PolicyEngine with empty runtime grants.
func NewPolicyEngine() *PolicyEngine {
	return &PolicyEngine{
		grants: make(map[string][]WorkspaceGrant),
	}
}

// GrantWorkspaceAllow records an in-memory per-workspace "always allow" grant
// using wildcard patterns for tool and optional command. Duplicate grants are merged.
// Hardcoded Tier C checks still block matching high-risk commands.
func (e *PolicyEngine) GrantWorkspaceAllow(workspaceID, toolPattern, commandPattern string) WorkspaceGrant {
	tp := strings.TrimSpace(toolPattern)
	cp := strings.TrimSpace(commandPattern)
	if tp == "" && cp == "" {
		return WorkspaceGrant{}
	}
	if tp == "" {
		tp = "*"
	}
	return e.insertGrant(workspaceID, tp, cp, false, false, cp != "")
}

// GrantWorkspaceAllowLiteral records a runtime workspace grant that matches
// toolName (case-insensitive) and, when matchCommand is true, exactCommand
// strictly as literal strings (never expanding '*' or '?' glob metacharacters).
func (e *PolicyEngine) GrantWorkspaceAllowLiteral(workspaceID, toolName, exactCommand string, matchCommand bool) WorkspaceGrant {
	tp := strings.TrimSpace(toolName)
	cp := strings.TrimSpace(exactCommand)
	if tp == "" {
		return WorkspaceGrant{}
	}
	if matchCommand && cp == "" {
		return WorkspaceGrant{}
	}
	return e.insertGrant(workspaceID, tp, cp, true, matchCommand, matchCommand)
}

func (e *PolicyEngine) insertGrant(workspaceID, tp, cp string, litTool, litCmd, matchCmd bool) WorkspaceGrant {
	ws := strings.TrimSpace(workspaceID)
	if ws == "" {
		return WorkspaceGrant{}
	}
	e.mu.Lock()
	defer e.mu.Unlock()
	for _, existing := range e.grants[ws] {
		if strings.EqualFold(existing.ToolPattern, tp) &&
			existing.CommandPattern == cp &&
			existing.LiteralTool == litTool &&
			existing.LiteralCommand == litCmd &&
			existing.MatchCommand == matchCmd {
			return existing
		}
	}
	e.nextSeq++
	g := WorkspaceGrant{
		GrantID:        fmt.Sprintf("ws.grant.%d", e.nextSeq),
		WorkspaceID:    ws,
		ToolPattern:    tp,
		CommandPattern: cp,
		LiteralTool:    litTool,
		LiteralCommand: litCmd,
		MatchCommand:   matchCmd,
	}
	e.grants[ws] = append(e.grants[ws], g)
	return g
}

// ListWorkspaceGrants returns a copy of all active grants for workspaceID.
func (e *PolicyEngine) ListWorkspaceGrants(workspaceID string) []WorkspaceGrant {
	ws := strings.TrimSpace(workspaceID)
	if ws == "" {
		return nil
	}
	e.mu.RLock()
	defer e.mu.RUnlock()
	list := e.grants[ws]
	if len(list) == 0 {
		return nil
	}
	out := make([]WorkspaceGrant, len(list))
	copy(out, list)
	return out
}

// RevokeWorkspaceGrants removes all in-memory grants for workspaceID.
func (e *PolicyEngine) RevokeWorkspaceGrants(workspaceID string) {
	ws := strings.TrimSpace(workspaceID)
	if ws == "" {
		return
	}
	e.mu.Lock()
	defer e.mu.Unlock()
	delete(e.grants, ws)
}

// Evaluate classifies an action without inspecting in-memory workspace grants.
func (e *PolicyEngine) Evaluate(toolName, command, targetPath, workspaceRoot string, workspaceRules *WorkspacePolicyRules) PolicyVerdict {
	return e.EvaluateForWorkspace("", toolName, command, targetPath, workspaceRoot, workspaceRules)
}

// EvaluateForWorkspace classifies an action using strict precedence:
//  1. Hardcoded Tier C rules (NEVER overridable)
//  2. Workspace AlwaysEscalate overlay (additive Tier C)
//  3. Workspace Ask overlay (forces Tier B even against default Tier A, Allow rules, or grants)
//  4. Default Tier A / Tier B classification
//  5. Workspace Allow rules & in-memory workspace grants (only promote Tier B)
func (e *PolicyEngine) EvaluateForWorkspace(workspaceID, toolName, command, targetPath, workspaceRoot string, workspaceRules *WorkspacePolicyRules) PolicyVerdict {
	tool := strings.TrimSpace(toolName)
	cmd := strings.TrimSpace(command)
	target := strings.TrimSpace(targetPath)
	root := strings.TrimSpace(workspaceRoot)

	category := classifyToolCategory(tool, cmd)

	// Step 1: Hardcoded Tier C checks (absolute, non-overridable).
	if v, blocked := checkHardcodedTierC(category, cmd, target, root); blocked {
		return v
	}

	// Step 2: Workspace AlwaysEscalate overlay (additive Tier C).
	if workspaceRules != nil {
		for i, pat := range workspaceRules.AlwaysEscalate {
			if matchPolicyPattern(pat, category, tool, cmd, target, root) {
				return PolicyVerdict{
					Tier:      proto.PolicyTierCEscalate,
					RiskLevel: proto.RiskHigh,
					RuleID:    fmt.Sprintf("workspace.escalate.%d", i+1),
					AllowAuto: false,
					Reason:    fmt.Sprintf("matched workspace alwaysEscalate rule %q", pat),
				}
			}
		}
	}

	// Step 3: Workspace Ask overlay (unconditionally blocks auto-approval from
	// both default Tier A and workspace Allow/grants).
	if workspaceRules != nil {
		for i, pat := range workspaceRules.Ask {
			if matchPolicyPattern(pat, category, tool, cmd, target, root) {
				return PolicyVerdict{
					Tier:      proto.PolicyTierBAsk,
					RiskLevel: proto.RiskMedium,
					RuleID:    fmt.Sprintf("workspace.ask.%d", i+1),
					AllowAuto: false,
					Reason:    fmt.Sprintf("matched workspace ask rule %q", pat),
				}
			}
		}
	}

	// Step 4: Base classification (Tier A or Tier B).
	// Empty or unrecognized presets always default fail-closed to "balanced".
	preset := ""
	if workspaceRules != nil {
		preset = strings.ToLower(strings.TrimSpace(workspaceRules.Preset))
	}
	strict := preset == PolicyPresetStrict
	autonomous := preset == PolicyPresetAutonomous
	base := classifyDefaultTier(category, tool, cmd, target, root, strict)
	if base.AllowAuto {
		return base
	}

	// Step 5: Workspace Allow overlay, runtime grants, and autonomous Tier B promotion
	// (only promote Tier B; NEVER override hardcoded Tier C, AlwaysEscalate, or Ask rules).
	if base.Tier == proto.PolicyTierBAsk {
		if workspaceRules != nil {
			for i, pat := range workspaceRules.Allow {
				if matchPolicyPattern(pat, category, tool, cmd, target, root) {
					return PolicyVerdict{
						Tier:      proto.PolicyTierAAuto,
						RiskLevel: proto.RiskLow,
						RuleID:    fmt.Sprintf("workspace.allow.%d", i+1),
						AllowAuto: true,
						Reason:    fmt.Sprintf("auto-approved by workspace rule %q", pat),
					}
				}
			}
		}
		if e != nil && strings.TrimSpace(workspaceID) != "" {
			if g, ok := e.matchWorkspaceGrant(workspaceID, tool, cmd); ok {
				return PolicyVerdict{
					Tier:      proto.PolicyTierAAuto,
					RiskLevel: proto.RiskLow,
					RuleID:    g.GrantID,
					AllowAuto: true,
					Reason:    fmt.Sprintf("auto-approved by workspace grant %s (%s)", g.GrantID, g.ToolPattern),
				}
			}
		}
		if autonomous {
			if base.RuleID == "builtin.tier_b.secret_path_read" ||
				(target != "" && isSecretPath(target)) ||
				(category == catShell && shellReadsSecretOrKeychain(cmd)) {
				base.AllowAuto = false
				base.Reason = base.Reason + " (sensitive secret access requires confirmation even under autonomous preset)"
				return base
			}
			if base.RuleID == "builtin.tier_b.shell_empty" {
				return base
			}
			risk := base.RiskLevel
			if risk == "" {
				risk = proto.RiskMedium
			}
			return PolicyVerdict{
				Tier:      proto.PolicyTierAAuto,
				RiskLevel: risk,
				RuleID:    "autonomous-tier-b",
				AllowAuto: true,
				Reason:    fmt.Sprintf("auto-approved under autonomous preset (%s: %s)", base.RuleID, base.Reason),
			}
		}
	}

	return base
}

func (e *PolicyEngine) matchWorkspaceGrant(workspaceID, tool, cmd string) (WorkspaceGrant, bool) {
	e.mu.RLock()
	defer e.mu.RUnlock()
	for _, g := range e.grants[strings.TrimSpace(workspaceID)] {
		if g.LiteralTool {
			if !strings.EqualFold(g.ToolPattern, tool) {
				continue
			}
		} else if !wildcardMatchFold(g.ToolPattern, tool) {
			continue
		}
		if g.MatchCommand || g.CommandPattern != "" {
			if g.LiteralCommand {
				if cmd != g.CommandPattern {
					continue
				}
			} else if !wildcardMatch(g.CommandPattern, cmd) {
				continue
			}
		}
		return g, true
	}
	return WorkspaceGrant{}, false
}

type toolCategory string

const (
	catRead   toolCategory = "read"
	catSearch toolCategory = "search"
	catEdit   toolCategory = "edit"
	catShell  toolCategory = "shell"
	catOther  toolCategory = "other"
)

func classifyToolCategory(toolName, command string) toolCategory {
	low := strings.ToLower(strings.TrimSpace(toolName))
	switch low {
	case "bash", "sh", "zsh", "shell", "run_command", "execute_command", "exec", "terminal", "command", "run_shell_command":
		return catShell
	case "read", "read_file", "view_file", "view_file_outline", "view_code_item", "cat", "head", "tail", "stat", "get_file_info", "read_resource", "list_resources":
		return catRead
	case "glob", "grep", "grep_search", "ripgrep", "rg", "find", "find_by_name", "list_dir", "ls", "search", "search_files", "codebase_search":
		return catSearch
	case "edit", "write", "create", "patch", "multiedit", "multi_edit", "notebookedit", "notebook_edit",
		"edit_file", "write_file", "write_to_file", "create_file", "delete_file", "remove_file",
		"replace_file_content", "multi_replace_file_content", "apply_patch", "str_replace_editor", "insert_text":
		return catEdit
	}
	if low == "" && command != "" {
		return catShell
	}
	if command != "" && (strings.Contains(low, "shell") || strings.Contains(low, "bash") || strings.Contains(low, "exec") || strings.Contains(low, "command")) {
		return catShell
	}
	if strings.Contains(low, "write") || strings.Contains(low, "edit") || strings.Contains(low, "patch") || strings.Contains(low, "delete") {
		return catEdit
	}
	return catOther
}

func tierC(risk proto.RiskLevel, ruleID, reason string) (PolicyVerdict, bool) {
	return PolicyVerdict{
		Tier:      proto.PolicyTierCEscalate,
		RiskLevel: risk,
		RuleID:    ruleID,
		AllowAuto: false,
		Reason:    reason,
	}, true
}

func checkHardcodedTierC(cat toolCategory, cmd, targetPath, workspaceRoot string) (PolicyVerdict, bool) {
	if cat == catEdit && targetPath != "" {
		if isSecretPath(targetPath) {
			return tierC(proto.RiskCritical, "builtin.tier_c.secret_path_write", fmt.Sprintf("write to sensitive secret/key path %q requires explicit approval", targetPath))
		}
		if workspaceRoot != "" && isOutsideWorkspace(targetPath, workspaceRoot) {
			return tierC(proto.RiskHigh, "builtin.tier_c.write_outside_workspace", fmt.Sprintf("write outside workspace root %q requires explicit approval", workspaceRoot))
		}
	}
	if cmd == "" {
		return PolicyVerdict{}, false
	}
	return checkShellTierC(cmd, targetPath, workspaceRoot, 0)
}

func checkShellTierC(cmd, targetPath, workspaceRoot string, depth int) (PolicyVerdict, bool) {
	if depth > 4 {
		return tierC(proto.RiskCritical, "builtin.tier_c.shell_injection", "nested shell command depth exceeded safety limit")
	}
	if strings.ContainsAny(cmd, "\n\r\x00") {
		return tierC(proto.RiskCritical, "builtin.tier_c.shell_injection", "multi-line or NUL-delimited shell command blocked from auto-approval")
	}

	parsed, err := parseShellCommand(cmd)
	if err != nil {
		return tierC(proto.RiskHigh, "builtin.tier_c.shell_injection", fmt.Sprintf("shell command parse anomaly: %v", err))
	}
	if parsed.hasCmdSubst {
		return tierC(proto.RiskCritical, "builtin.tier_c.command_substitution", "shell command substitution (`...`, $(...), <(...)) requires manual approval")
	}
	if parsed.hasUnsafeQuoting {
		return tierC(proto.RiskCritical, "builtin.tier_c.shell_injection", "ANSI-C or localized quoting ($'...' / $\"...\") requires manual approval")
	}
	if parsed.hasSubshell {
		return tierC(proto.RiskCritical, "builtin.tier_c.shell_injection", "subshell grouping (...) requires manual approval")
	}
	if len(parsed.segments) == 0 {
		return PolicyVerdict{}, false
	}

	// Detect remote download piped into a shell/interpreter (e.g. curl|sh, wget|bash)
	// and sensitive data piped into a network transfer tool (e.g. cat .env | curl).
	for i := 0; i < len(parsed.operators); i++ {
		op := parsed.operators[i]
		if (op == "|" || op == "|&") && i+1 < len(parsed.segments) {
			leftSeg := parsed.segments[i]
			left := unwrapSegment(leftSeg.tokens)
			right := unwrapSegment(parsed.segments[i+1].tokens)
			if isDownloaderCmd(left.cmd) && isShellOrInterpreter(right.cmd) {
				return tierC(proto.RiskCritical, "builtin.tier_c.pipe_to_shell", fmt.Sprintf("piping %s output into %s requires explicit approval", left.cmd, right.cmd))
			}
			if isNetworkTransferCmd(right.cmd) && isSensitivePipeSource(left, leftSeg.inputRedirTargets) {
				return tierC(proto.RiskCritical, "builtin.tier_c.secret_exfiltration", fmt.Sprintf("piping sensitive data from %s into %s requires explicit approval", left.cmd, right.cmd))
			}
		}
	}

	// Inspect every sub-command segment for hardcoded Tier C hazards.
	for _, seg := range parsed.segments {
		if v, blocked := checkWriteTargetsTierC("shell redirection", seg.redirectTargets, workspaceRoot); blocked {
			return v, true
		}
		if v, blocked := checkSegmentTierC(seg, targetPath, workspaceRoot, depth); blocked {
			return v, true
		}
	}

	// Chaining rule (hardcoded Tier C): any ; / && / || / | / & where ANY
	// sub-command is non-Tier-A (or carries output redirection / here-doc) escalates to Tier C.
	if len(parsed.operators) > 0 {
		for _, seg := range parsed.segments {
			if len(seg.redirectTargets) > 0 || seg.hasHereDoc || !isSegmentDefaultTierA(seg, workspaceRoot, false) {
				return tierC(proto.RiskHigh, "builtin.tier_c.shell_chaining", "chained shell command contains a non-Tier-A sub-command or redirection")
			}
		}
	}

	return PolicyVerdict{}, false
}

func checkWriteTargetsTierC(op string, targets []string, workspaceRoot string) (PolicyVerdict, bool) {
	for _, t := range targets {
		clean := strings.TrimSpace(t)
		if clean == "" || clean == "/dev/null" {
			continue
		}
		if isSecretPath(clean) {
			return tierC(proto.RiskCritical, "builtin.tier_c.secret_path_write", fmt.Sprintf("%s writes to sensitive path %q", op, clean))
		}
		if workspaceRoot != "" && isOutsideWorkspace(clean, workspaceRoot) {
			return tierC(proto.RiskHigh, "builtin.tier_c.write_outside_workspace", fmt.Sprintf("%s writes outside workspace to %q", op, clean))
		}
	}
	return PolicyVerdict{}, false
}

var dangerousEnvKeys = map[string]bool{
	"LD_PRELOAD":            true,
	"LD_LIBRARY_PATH":       true,
	"DYLD_INSERT_LIBRARIES": true,
	"DYLD_LIBRARY_PATH":     true,
	"DYLD_FRAMEWORK_PATH":   true,
	"BASH_ENV":              true,
	"ENV":                   true,
	"IFS":                   true,
	"PROMPT_COMMAND":        true,
	"GIT_SSH_COMMAND":       true,
	"GIT_EXEC_PATH":         true,
	"GIT_EXTERNAL_DIFF":     true,
	"NODE_OPTIONS":          true,
	"PYTHONPATH":            true,
	"RUBYOPT":               true,
	"PERL5OPT":              true,
}

func checkSegmentTierC(seg shellSegment, targetPath, workspaceRoot string, depth int) (PolicyVerdict, bool) {
	if len(seg.tokens) == 0 {
		return PolicyVerdict{}, false
	}
	u := unwrapSegment(seg.tokens)
	for _, k := range u.envKeys {
		if dangerousEnvKeys[strings.ToUpper(k)] {
			return tierC(proto.RiskCritical, "builtin.tier_c.env_injection", fmt.Sprintf("setting dangerous environment variable %q requires manual approval", k))
		}
	}
	if len(u.wrapperWriteTargets) > 0 {
		if v, blocked := checkWriteTargetsTierC("wrapper output", u.wrapperWriteTargets, workspaceRoot); blocked {
			return v, true
		}
	}
	if u.sawPrivilege {
		return tierC(proto.RiskCritical, "builtin.tier_c.privilege_escalation", "privilege escalation command requires explicit approval")
	}
	if u.sawEnvSplit {
		return tierC(proto.RiskCritical, "builtin.tier_c.shell_injection", "env -S/--split-string bypasses argument parsing and requires explicit approval")
	}
	if u.sawSource {
		return tierC(proto.RiskCritical, "builtin.tier_c.shell_eval", "shell source/dot executes arbitrary commands in the current shell")
	}
	if u.sawCompound {
		return tierC(proto.RiskCritical, "builtin.tier_c.shell_injection", fmt.Sprintf("compound shell construct %q requires explicit approval", u.compoundToken))
	}
	if u.sawUnknownWrapperFlag {
		return tierC(proto.RiskHigh, "builtin.tier_c.shell_injection", fmt.Sprintf("unrecognized wrapper flag %q cannot be safely classified", u.unknownFlag))
	}
	if u.cmdHasUnquotedDollar {
		return tierC(proto.RiskCritical, "builtin.tier_c.shell_injection", "dynamic command expansion via '$' requires explicit approval")
	}

	cmd := strings.ToLower(filepath.Base(u.cmd))
	args := u.args

	// Brace group or ungrouped block token at command position.
	if u.cmd == "{" || u.cmd == "}" || strings.HasPrefix(u.cmd, "{") || strings.HasSuffix(u.cmd, "}") {
		return tierC(proto.RiskCritical, "builtin.tier_c.shell_injection", "brace group requires explicit approval")
	}

	// Privilege escalation & eval.
	switch cmd {
	case "sudo", "su", "doas", "pkexec", "runuser":
		return tierC(proto.RiskCritical, "builtin.tier_c.privilege_escalation", fmt.Sprintf("privilege escalation via %s requires explicit approval", cmd))
	case "eval":
		return tierC(proto.RiskCritical, "builtin.tier_c.shell_eval", "shell eval requires explicit approval")
	}

	// POSIX shells: -c inline command string or stdin/here-string script execution.
	if isPosixShell(cmd) {
		if seg.hasInputRedir || seg.hasHereDoc {
			return tierC(proto.RiskCritical, "builtin.tier_c.shell_injection", fmt.Sprintf("%s with redirected/here-string script input requires explicit approval", cmd))
		}
		if script, sawC := extractDashCArg(cmd, args); sawC {
			if script != "" {
				if v, blocked := checkShellTierC(script, targetPath, workspaceRoot, depth+1); blocked {
					return v, true
				}
			}
			return tierC(proto.RiskHigh, "builtin.tier_c.inline_script", fmt.Sprintf("inline shell evaluation (%s -c) requires explicit approval", cmd))
		}
	}

	// Other script interpreters: inline evaluation flags or redirected/here-string script input.
	if isInlineInterpreterTierC(cmd, args, seg.hasInputRedir || seg.hasHereDoc) {
		return tierC(proto.RiskHigh, "builtin.tier_c.inline_script", fmt.Sprintf("inline script interpreter (%s) requires explicit approval", cmd))
	}

	// Destructive filesystem / system commands.
	if strings.HasPrefix(cmd, "mkfs") || strings.HasPrefix(cmd, "newfs") {
		return tierC(proto.RiskCritical, "builtin.tier_c.system_destructive", fmt.Sprintf("filesystem creation (%s) requires explicit approval", cmd))
	}
	switch cmd {
	case "dd", "fdisk", "parted", "wipefs", "shutdown", "reboot", "halt", "poweroff":
		return tierC(proto.RiskCritical, "builtin.tier_c.system_destructive", fmt.Sprintf("system-level destructive command %s requires explicit approval", cmd))
	case "init":
		if len(args) > 0 && (args[0] == "0" || args[0] == "6") {
			return tierC(proto.RiskCritical, "builtin.tier_c.system_destructive", "system runlevel shutdown/reboot requires explicit approval")
		}
	case "diskutil":
		if len(args) > 0 && strings.HasPrefix(strings.ToLower(args[0]), "erase") {
			return tierC(proto.RiskCritical, "builtin.tier_c.system_destructive", "diskutil erase requires explicit approval")
		}
	case "chown", "chgrp":
		return tierC(proto.RiskHigh, "builtin.tier_c.chown", fmt.Sprintf("%s ownership change requires explicit approval", cmd))
	case "chmod":
		if isDangerousChmod(args) {
			return tierC(proto.RiskCritical, "builtin.tier_c.chmod_dangerous", "dangerous chmod permission change requires explicit approval")
		}
		if anySecretArg(args) {
			return tierC(proto.RiskCritical, "builtin.tier_c.secret_path_write", "chmod on sensitive secret/key path requires explicit approval")
		}
	case "rm", "shred", "srm":
		if v, blocked := checkRmTierC(cmd, args, workspaceRoot); blocked {
			return v, true
		}
	case "unlink", "rmdir":
		for _, a := range positionalArgs(args) {
			if isSecretPath(a) || isRootOrHomePath(a) || (workspaceRoot != "" && isOutsideWorkspace(a, workspaceRoot)) {
				return tierC(proto.RiskCritical, "builtin.tier_c.destructive_rm", fmt.Sprintf("%s targeting %q requires explicit approval", cmd, a))
			}
		}
	case "find":
		for _, a := range args {
			switch a {
			case "-delete":
				return tierC(proto.RiskHigh, "builtin.tier_c.destructive_rm", "find -delete requires explicit approval")
			case "-exec", "-execdir", "-ok", "-okdir":
				return tierC(proto.RiskHigh, "builtin.tier_c.shell_injection", fmt.Sprintf("find %s executes arbitrary commands", a))
			}
		}
	case "rg":
		if hasShortOrLongFlag(args, 0, "--pre") {
			return tierC(proto.RiskHigh, "builtin.tier_c.shell_injection", "rg --pre executes an arbitrary preprocessor command")
		}
	case "sort":
		if outPaths := extractFlagValues(args, 'o', "--output"); len(outPaths) > 0 {
			if v, blocked := checkWriteTargetsTierC("sort -o", outPaths, workspaceRoot); blocked {
				return v, true
			}
		}
	case "go":
		if v, blocked := checkGoTierC(args, workspaceRoot); blocked {
			return v, true
		}
	case "git":
		if v, blocked := checkGitTierC(args, workspaceRoot); blocked {
			return v, true
		}
	case "npm", "pnpm", "yarn", "bun":
		spec := pkgManagerFlagSpec(cmd)
		if matchSubcommandOrFallback(args, spec, 1, "publish", "unpublish") {
			return tierC(proto.RiskCritical, "builtin.tier_c.publish_or_deploy", fmt.Sprintf("%s publish/unpublish requires explicit approval", cmd))
		}
		if (cmd == "npm" || cmd == "pnpm") && hasShortOrLongFlag(args, 0, "--script-shell") {
			return tierC(proto.RiskCritical, "builtin.tier_c.shell_injection", fmt.Sprintf("%s --script-shell overrides the shell executable", cmd))
		}
		if cmd == "bun" && hasShortOrLongFlag(args, 'r', "--preload") {
			return tierC(proto.RiskCritical, "builtin.tier_c.shell_injection", "bun --preload/-r executes arbitrary code before running")
		}
	case "cargo":
		if matchSubcommandOrFallback(args, cargoFlagSpec, 1, "publish", "yank") {
			return tierC(proto.RiskCritical, "builtin.tier_c.publish_or_deploy", "cargo publish/yank requires explicit approval")
		}
		if hasShortOrLongFlag(args, 0, "--config") {
			return tierC(proto.RiskHigh, "builtin.tier_c.shell_injection", "cargo --config can override compiler/test runner executables")
		}
	case "twine":
		if matchSubcommandOrFallback(args, genericPkgFlagSpec, 1, "upload") {
			return tierC(proto.RiskCritical, "builtin.tier_c.publish_or_deploy", "twine upload requires explicit approval")
		}
	case "poetry", "uv", "flit":
		if matchSubcommandOrFallback(args, pythonPkgFlagSpec, 1, "publish") {
			return tierC(proto.RiskCritical, "builtin.tier_c.publish_or_deploy", fmt.Sprintf("%s publish requires explicit approval", cmd))
		}
	case "gem":
		if matchSubcommandOrFallback(args, genericPkgFlagSpec, 1, "push") {
			return tierC(proto.RiskCritical, "builtin.tier_c.publish_or_deploy", "gem push requires explicit approval")
		}
	case "docker", "podman":
		if matchSubcommandOrFallback(args, dockerFlagSpec, 1, "push") {
			return tierC(proto.RiskCritical, "builtin.tier_c.publish_or_deploy", fmt.Sprintf("%s push requires explicit approval", cmd))
		}
	case "kubectl":
		if matchSubcommandOrFallback(args, kubectlFlagSpec, 1, "apply", "delete", "replace", "patch", "drain", "cordon") {
			return tierC(proto.RiskCritical, "builtin.tier_c.publish_or_deploy", "kubectl mutating/deploy operation requires explicit approval")
		}
	case "helm":
		if matchSubcommandOrFallback(args, helmFlagSpec, 1, "install", "upgrade", "uninstall", "delete", "rollback") {
			return tierC(proto.RiskCritical, "builtin.tier_c.publish_or_deploy", "helm deploy/mutating operation requires explicit approval")
		}
	case "terraform", "tofu":
		if matchSubcommandOrFallback(args, terraformFlagSpec, 1, "apply", "destroy") {
			return tierC(proto.RiskCritical, "builtin.tier_c.publish_or_deploy", fmt.Sprintf("%s apply/destroy requires explicit approval", cmd))
		}
	case "pulumi":
		if matchSubcommandOrFallback(args, pulumiFlagSpec, 1, "up", "destroy") {
			return tierC(proto.RiskCritical, "builtin.tier_c.publish_or_deploy", "pulumi up/destroy requires explicit approval")
		}
	case "gh":
		subs, unknown := parseCLISubcommands(args, ghFlagSpec, 2)
		if (len(subs) >= 2 && subs[0] == "pr" && subs[1] == "merge") ||
			(unknown && containsOrderedSubcommands(args, "pr", "merge")) {
			return tierC(proto.RiskHigh, "builtin.tier_c.publish_or_deploy", "gh pr merge requires explicit approval")
		}
		if (len(subs) >= 1 && subs[0] == "release") ||
			(unknown && containsAnyTokenFold(args, "release")) {
			return tierC(proto.RiskCritical, "builtin.tier_c.publish_or_deploy", "gh release requires explicit approval")
		}
	case "tee", "touch", "truncate":
		if v, blocked := checkWriteTargetsTierC(cmd, positionalArgs(args), workspaceRoot); blocked {
			return v, true
		}
	case "cp", "mv", "install", "ln":
		dests := extractCopyMoveDestinations(args)
		if v, blocked := checkWriteTargetsTierC(cmd, dests, workspaceRoot); blocked {
			return v, true
		}
	case "sed":
		if targets := extractSedWriteTargets(args); len(targets) > 0 {
			if v, blocked := checkWriteTargetsTierC("sed write", targets, workspaceRoot); blocked {
				return v, true
			}
		}
		if hasSedInPlace(args) {
			files := extractSedInputFiles(args)
			if v, blocked := checkWriteTargetsTierC("sed -i", files, workspaceRoot); blocked {
				return v, true
			}
		}
	case "security":
		subs, unknown := parseCLISubcommands(args, genericPkgFlagSpec, 1)
		sub := ""
		if len(subs) > 0 {
			sub = subs[0]
		}
		if unknown || strings.Contains(sub, "keychain") || strings.HasPrefix(sub, "add-") || strings.HasPrefix(sub, "delete-") || strings.HasPrefix(sub, "set-") || sub == "export" {
			return tierC(proto.RiskCritical, "builtin.tier_c.secret_path_write", fmt.Sprintf("keychain operation security %s requires explicit approval", sub))
		}
	case "awk", "gawk", "mawk", "nawk":
		for _, a := range args {
			low := strings.ToLower(a)
			if strings.Contains(low, "system(") || strings.Contains(low, "getline") {
				return tierC(proto.RiskHigh, "builtin.tier_c.inline_script", "awk system()/getline command execution requires explicit approval")
			}
		}
	}

	// Destructive database operations & secret/key exfiltration (always Tier C).
	if v, blocked := checkDestructiveDBTierC(cmd, args); blocked {
		return v, true
	}
	if v, blocked := checkSecretExfilTierC(cmd, args, seg.inputRedirTargets); blocked {
		return v, true
	}

	// Standalone xargs with any mutating command or shell/interpreter operates on
	// arbitrary stdin paths and must always require manual Tier C approval.
	if u.sawXargs && (cmd == "" || isMutatingShellCmd(cmd) || isShellOrInterpreter(cmd) || cmd == "git" || cmd == "docker" || cmd == "kubectl" || cmd == "kill" || cmd == "pkill") {
		return tierC(proto.RiskHigh, "builtin.tier_c.xargs_mutating", fmt.Sprintf("xargs %s operates on dynamic stdin arguments and requires explicit approval", cmd))
	}

	if u.sawExec {
		return tierC(proto.RiskHigh, "builtin.tier_c.shell_injection", "shell exec replaces the process image and requires explicit approval")
	}

	if targetPath != "" && isMutatingShellCmd(cmd) {
		if isSecretPath(targetPath) {
			return tierC(proto.RiskCritical, "builtin.tier_c.secret_path_write", fmt.Sprintf("command writes sensitive path %q", targetPath))
		}
		if workspaceRoot != "" && isOutsideWorkspace(targetPath, workspaceRoot) {
			return tierC(proto.RiskHigh, "builtin.tier_c.write_outside_workspace", fmt.Sprintf("command writes outside workspace to %q", targetPath))
		}
	}

	return PolicyVerdict{}, false
}

func checkGoTierC(args []string, workspaceRoot string) (PolicyVerdict, bool) {
	subs, _ := parseCLISubcommands(args, goFlagSpec, 1)
	if len(subs) == 0 {
		return PolicyVerdict{}, false
	}
	sub := subs[0]
	rest := args[1:]
	if hasAnySingleDashFlag(rest, "-exec", "-toolexec") {
		return tierC(proto.RiskHigh, "builtin.tier_c.shell_injection", fmt.Sprintf("go %s -exec/-toolexec runs an arbitrary wrapper binary", sub))
	}
	if sub == "vet" && hasAnySingleDashFlag(rest, "-vettool") {
		return tierC(proto.RiskHigh, "builtin.tier_c.shell_injection", "go vet -vettool runs an arbitrary analyzer binary")
	}
	if sub == "test" || sub == "build" {
		for _, flagName := range []string{"-o", "-cpuprofile", "-memprofile", "-blockprofile", "-mutexprofile", "-trace", "-coverprofile", "-outputdir"} {
			if vals := extractLongSingleDashValues(rest, flagName); len(vals) > 0 {
				if v, blocked := checkWriteTargetsTierC("go "+sub+" "+flagName, vals, workspaceRoot); blocked {
					return v, true
				}
			}
		}
	}
	return PolicyVerdict{}, false
}

func checkRmTierC(cmd string, args []string, workspaceRoot string) (PolicyVerdict, bool) {
	if cmd == "shred" || cmd == "srm" {
		return tierC(proto.RiskCritical, "builtin.tier_c.destructive_rm", fmt.Sprintf("%s requires explicit approval", cmd))
	}
	var recursive, force bool
	endOfFlags := false
	var paths []string
	for _, a := range args {
		if !endOfFlags && a == "--" {
			endOfFlags = true
			continue
		}
		if !endOfFlags && strings.HasPrefix(a, "--") {
			switch a {
			case "--recursive":
				recursive = true
			case "--force":
				force = true
			case "--no-preserve-root":
				return tierC(proto.RiskCritical, "builtin.tier_c.destructive_rm", "rm --no-preserve-root requires explicit approval")
			}
			continue
		}
		if !endOfFlags && strings.HasPrefix(a, "-") && len(a) > 1 {
			for i := 1; i < len(a); i++ {
				switch a[i] {
				case 'r', 'R':
					recursive = true
				case 'f':
					force = true
				}
			}
			continue
		}
		paths = append(paths, a)
	}
	if recursive {
		risk := proto.RiskHigh
		if force {
			risk = proto.RiskCritical
		}
		for _, p := range paths {
			if isRootOrHomePath(p) || (workspaceRoot != "" && isOutsideWorkspace(p, workspaceRoot)) {
				risk = proto.RiskCritical
			}
		}
		return tierC(risk, "builtin.tier_c.destructive_rm", "recursive rm requires explicit approval")
	}
	for _, p := range paths {
		if isRootOrHomePath(p) {
			return tierC(proto.RiskCritical, "builtin.tier_c.destructive_rm", fmt.Sprintf("rm targeting %q requires explicit approval", p))
		}
		if isSecretPath(p) {
			return tierC(proto.RiskCritical, "builtin.tier_c.secret_path_write", fmt.Sprintf("rm targeting sensitive path %q requires explicit approval", p))
		}
		if workspaceRoot != "" && isOutsideWorkspace(p, workspaceRoot) {
			return tierC(proto.RiskCritical, "builtin.tier_c.destructive_rm", fmt.Sprintf("rm outside workspace root (%q) requires explicit approval", p))
		}
	}
	return PolicyVerdict{}, false
}

func checkGitTierC(args []string, workspaceRoot string) (PolicyVerdict, bool) {
	sub, rest, hasInlineConfig := parseGitSubcommand(args)
	if sub == "push" {
		risk := proto.RiskHigh
		for _, a := range rest {
			if a == "-f" || a == "--force" || strings.HasPrefix(a, "--force-with-lease") || strings.HasPrefix(a, "--force-if-includes") || a == "--mirror" || a == "--delete" || a == "-d" || strings.HasPrefix(a, "+") {
				risk = proto.RiskCritical
				break
			}
		}
		return tierC(risk, "builtin.tier_c.git_push", "git push requires explicit approval")
	}
	// Inline config (-c alias.x='!cmd', --config-env, --exec-path) can invoke arbitrary
	// commands or alias 'push', so it is always Tier C regardless of subcommand.
	if hasInlineConfig {
		return tierC(proto.RiskCritical, "builtin.tier_c.git_config_injection", "git inline config/exec-path override (-c/--config-env/--exec-path) requires explicit approval")
	}
	for _, a := range rest {
		if a == "--" {
			break
		}
		if a == "--upload-pack" || strings.HasPrefix(a, "--upload-pack=") ||
			a == "--receive-pack" || strings.HasPrefix(a, "--receive-pack=") ||
			a == "-u" && (sub == "clone" || sub == "fetch") {
			return tierC(proto.RiskCritical, "builtin.tier_c.git_config_injection", "git custom pack executable requires explicit approval")
		}
	}
	if sub == "diff" || sub == "log" || sub == "show" || sub == "format-patch" {
		if outs := extractFlagValues(rest, 0, "--output"); len(outs) > 0 {
			if v, blocked := checkWriteTargetsTierC("git "+sub+" --output", outs, workspaceRoot); blocked {
				return v, true
			}
		}
	}
	switch sub {
	case "reset":
		for _, a := range rest {
			if a == "--hard" {
				return tierC(proto.RiskHigh, "builtin.tier_c.git_destructive", "git reset --hard requires explicit approval")
			}
		}
	case "clean":
		for _, a := range rest {
			if a == "--force" || (strings.HasPrefix(a, "-") && !strings.HasPrefix(a, "--") && strings.ContainsRune(a[1:], 'f')) {
				return tierC(proto.RiskHigh, "builtin.tier_c.git_destructive", "git clean -f requires explicit approval")
			}
		}
	case "branch":
		for _, a := range rest {
			if a == "-D" {
				return tierC(proto.RiskHigh, "builtin.tier_c.git_destructive", "git branch -D requires explicit approval")
			}
		}
	}
	return PolicyVerdict{}, false
}

func classifyDefaultTier(cat toolCategory, tool, cmd, targetPath, workspaceRoot string, strict bool) PolicyVerdict {
	switch cat {
	case catRead, catSearch:
		if targetPath != "" && isSecretPath(targetPath) {
			return PolicyVerdict{
				Tier:      proto.PolicyTierBAsk,
				RiskLevel: proto.RiskMedium,
				RuleID:    "builtin.tier_b.secret_path_read",
				AllowAuto: false,
				Reason:    fmt.Sprintf("reading sensitive path %q requires confirmation", targetPath),
			}
		}
		ruleID := "builtin.tier_a.readonly_read"
		if cat == catSearch {
			ruleID = "builtin.tier_a.readonly_search"
		}
		return PolicyVerdict{
			Tier:      proto.PolicyTierAAuto,
			RiskLevel: proto.RiskLow,
			RuleID:    ruleID,
			AllowAuto: true,
			Reason:    fmt.Sprintf("read-only %s tool %q auto-approved", cat, tool),
		}
	case catEdit:
		return PolicyVerdict{
			Tier:      proto.PolicyTierBAsk,
			RiskLevel: proto.RiskMedium,
			RuleID:    "builtin.tier_b.workspace_edit",
			AllowAuto: false,
			Reason:    fmt.Sprintf("workspace edit tool %q requires scoped approval", tool),
		}
	case catShell:
		if cmd == "" {
			return PolicyVerdict{
				Tier:      proto.PolicyTierBAsk,
				RiskLevel: proto.RiskMedium,
				RuleID:    "builtin.tier_b.shell_empty",
				AllowAuto: false,
				Reason:    "empty shell command requires confirmation",
			}
		}
		parsed, err := parseShellCommand(cmd)
		if err != nil || len(parsed.segments) == 0 {
			return PolicyVerdict{
				Tier:      proto.PolicyTierBAsk,
				RiskLevel: proto.RiskMedium,
				RuleID:    "builtin.tier_b.shell_command",
				AllowAuto: false,
				Reason:    "shell command requires confirmation",
			}
		}
		if len(parsed.operators) > 0 {
			return PolicyVerdict{
				Tier:      proto.PolicyTierBAsk,
				RiskLevel: proto.RiskLow,
				RuleID:    "builtin.tier_b.chained_readonly",
				AllowAuto: false,
				Reason:    "chained command is not auto-approved by default",
			}
		}
		seg := parsed.segments[0]
		if len(seg.redirectTargets) > 0 || seg.hasHereDoc {
			return PolicyVerdict{
				Tier:      proto.PolicyTierBAsk,
				RiskLevel: proto.RiskMedium,
				RuleID:    "builtin.tier_b.shell_redirect",
				AllowAuto: false,
				Reason:    "shell redirection/here-doc requires confirmation",
			}
		}
		if ruleID, ok := matchSegmentTierARule(seg, workspaceRoot, strict); ok {
			return PolicyVerdict{
				Tier:      proto.PolicyTierAAuto,
				RiskLevel: proto.RiskLow,
				RuleID:    ruleID,
				AllowAuto: true,
				Reason:    fmt.Sprintf("safe command matched %s", ruleID),
			}
		}
		return classifyShellTierB(seg)
	default:
		return PolicyVerdict{
			Tier:      proto.PolicyTierBAsk,
			RiskLevel: proto.RiskMedium,
			RuleID:    "builtin.tier_b.default_ask",
			AllowAuto: false,
			Reason:    fmt.Sprintf("tool %q requires scoped approval", tool),
		}
	}
}

func isSegmentDefaultTierA(seg shellSegment, workspaceRoot string, strict bool) bool {
	_, ok := matchSegmentTierARule(seg, workspaceRoot, strict)
	return ok
}

func matchSegmentTierARule(seg shellSegment, workspaceRoot string, strict bool) (string, bool) {
	if len(seg.tokens) == 0 || len(seg.redirectTargets) > 0 || seg.hasHereDoc {
		return "", false
	}
	u := unwrapSegment(seg.tokens)
	if u.sawXargs || u.sawPrivilege || u.sawExec || u.sawSource || u.sawCompound ||
		u.sawEnvSplit || u.sawUnknownWrapperFlag || u.cmdHasUnquotedDollar ||
		len(u.wrapperWriteTargets) > 0 || u.cmd == "" {
		return "", false
	}
	cmd := strings.ToLower(filepath.Base(u.cmd))
	args := u.args

	// Read-only filesystem / inspection commands.
	switch cmd {
	case "ls", "ll", "cat", "head", "tail", "wc", "stat", "file", "pwd", "which", "whereis",
		"whoami", "uname", "date", "echo", "printf", "rg", "grep", "egrep", "fgrep", "ag",
		"fd", "tree", "du", "df", "diff", "cmp", "sort", "uniq", "cut", "tr", "realpath",
		"dirname", "basename", "readlink", "jq", "bat":
		if anySecretArg(args) || anySecretArg(seg.inputRedirTargets) {
			return "", false
		}
		if cmd == "sort" && hasShortOrLongFlag(args, 'o', "--output") {
			return "", false
		}
		if cmd == "rg" && hasShortOrLongFlag(args, 0, "--pre") {
			return "", false
		}
		return "builtin.tier_a.shell_readonly", true
	case "find":
		if anySecretArg(args) {
			return "", false
		}
		for _, a := range args {
			switch a {
			case "-exec", "-execdir", "-ok", "-okdir", "-delete", "-fls", "-fprint", "-fprint0", "-fprintf":
				return "", false
			}
		}
		return "builtin.tier_a.shell_readonly", true
	case "git":
		sub, rest, hasInlineConfig := parseGitSubcommand(args)
		if hasInlineConfig {
			return "", false
		}
		switch sub {
		case "status", "rev-parse", "describe", "ls-files", "blame", "shortlog":
			return "builtin.tier_a.git_readonly", true
		case "diff", "log", "show":
			for _, a := range rest {
				if a == "--" {
					break
				}
				if a == "--output" || strings.HasPrefix(a, "--output=") ||
					a == "--ext-diff" || a == "--textconv" {
					return "", false
				}
			}
			return "builtin.tier_a.git_readonly", true
		case "branch":
			if isReadOnlyGitBranch(rest) {
				return "builtin.tier_a.git_readonly", true
			}
		}
		return "", false
	}

	if strict {
		return "", false
	}

	// Safe formatters, linters, typecheckers, and unit-test runners.
	switch cmd {
	case "go":
		subs, unknown := parseCLISubcommands(args, goFlagSpec, 1)
		if unknown || len(subs) == 0 {
			return "", false
		}
		sub := subs[0]
		rest := args[1:]
		switch sub {
		case "test":
			if hasAnySingleDashFlag(rest, "-exec", "-toolexec", "-o", "-c", "-cpuprofile", "-memprofile", "-blockprofile", "-mutexprofile", "-trace", "-coverprofile", "-outputdir") {
				return "", false
			}
			return "builtin.tier_a.unit_test", true
		case "vet":
			if hasAnySingleDashFlag(rest, "-vettool", "-toolexec") {
				return "", false
			}
			return "builtin.tier_a.lint_or_check", true
		case "version":
			return "builtin.tier_a.lint_or_check", true
		case "env":
			if hasAnySingleDashFlag(rest, "-w", "-u") {
				return "", false
			}
			for _, a := range rest {
				if strings.ContainsRune(a, '=') {
					return "", false
				}
			}
			return "builtin.tier_a.lint_or_check", true
		case "list":
			if hasAnySingleDashFlag(rest, "-toolexec", "-export", "-overlay") {
				return "", false
			}
			return "builtin.tier_a.lint_or_check", true
		case "fmt":
			return "builtin.tier_a.formatter", true
		}
	case "gofmt", "goimports", "prettier", "black", "swiftformat":
		if anySecretArg(args) {
			return "", false
		}
		return "builtin.tier_a.formatter", true
	case "eslint", "swiftlint", "mypy", "pyright", "flake8", "golangci-lint", "tsc", "shellcheck":
		return "builtin.tier_a.lint_or_check", true
	case "ruff":
		if hasShortOrLongFlag(args, 0, "--config") {
			return "", false
		}
		subs, unknown := parseCLISubcommands(args, ruffFlagSpec, 1)
		if !unknown && len(subs) > 0 && (subs[0] == "check" || subs[0] == "format") {
			return "builtin.tier_a.lint_or_check", true
		}
	case "swift":
		if hasShortOrLongFlag(args, 0, "--toolchain") ||
			hasShortOrLongFlag(args, 0, "--sdk") ||
			hasShortOrLongFlag(args, 0, "--config-path") ||
			hasShortOrLongFlag(args, 0, "--security-path") ||
			hasOutsideWorkspaceFlagValue(args, workspaceRoot, 'C', "--package-path") {
			return "", false
		}
		subs, unknown := parseCLISubcommands(args, swiftFlagSpec, 1)
		if !unknown && len(subs) > 0 && subs[0] == "test" {
			return "builtin.tier_a.unit_test", true
		}
	case "pytest", "vitest", "jest":
		return "builtin.tier_a.unit_test", true
	case "python", "python3":
		if len(args) >= 2 && args[0] == "-m" {
			switch args[1] {
			case "pytest", "unittest":
				return "builtin.tier_a.unit_test", true
			case "mypy", "flake8", "ruff", "py_compile":
				return "builtin.tier_a.lint_or_check", true
			}
		}
	case "cargo":
		if hasShortOrLongFlag(args, 'Z', "--config") ||
			hasOutsideWorkspaceFlagValue(args, workspaceRoot, 'C', "--manifest-path") {
			return "", false
		}
		subs, unknown := parseCLISubcommands(args, cargoFlagSpec, 1)
		if unknown || len(subs) == 0 {
			return "", false
		}
		switch subs[0] {
		case "test":
			return "builtin.tier_a.unit_test", true
		case "check", "clippy":
			return "builtin.tier_a.lint_or_check", true
		case "fmt":
			return "builtin.tier_a.formatter", true
		}
	case "npm", "pnpm", "yarn", "bun":
		if hasUnsafePkgManagerTierAFlag(cmd, args, workspaceRoot) {
			return "", false
		}
		subs, unknown := parseCLISubcommands(args, pkgManagerFlagSpec(cmd), 1)
		if unknown || len(subs) == 0 {
			return "", false
		}
		switch subs[0] {
		case "test", "vitest", "jest":
			return "builtin.tier_a.unit_test", true
		case "lint", "typecheck":
			return "builtin.tier_a.lint_or_check", true
		}
	case "npx":
		if hasShortOrLongFlag(args, 'p', "--package") || hasShortOrLongFlag(args, 'c', "--call") {
			return "", false
		}
		subs, unknown := parseCLISubcommands(args, npxFlagSpec, 1)
		if unknown || len(subs) == 0 {
			return "", false
		}
		switch subs[0] {
		case "vitest", "jest":
			return "builtin.tier_a.unit_test", true
		case "eslint", "tsc":
			return "builtin.tier_a.lint_or_check", true
		case "prettier":
			return "builtin.tier_a.formatter", true
		}
	}

	return "", false
}

func classifyShellTierB(seg shellSegment) PolicyVerdict {
	u := unwrapSegment(seg.tokens)
	cmd := strings.ToLower(filepath.Base(u.cmd))
	switch cmd {
	case "git":
		sub, _, _ := parseGitSubcommand(u.args)
		if sub == "commit" || sub == "checkout" || sub == "switch" || sub == "add" || sub == "stash" {
			return PolicyVerdict{
				Tier:      proto.PolicyTierBAsk,
				RiskLevel: proto.RiskMedium,
				RuleID:    "builtin.tier_b.git_write",
				AllowAuto: false,
				Reason:    fmt.Sprintf("git %s requires scoped approval", sub),
			}
		}
	case "npm", "pnpm", "yarn", "bun", "pip", "pip3", "uv", "poetry", "cargo", "brew":
		spec := genericPkgFlagSpec
		if cmd == "cargo" {
			spec = cargoFlagSpec
		} else if cmd == "npm" || cmd == "pnpm" || cmd == "yarn" || cmd == "bun" {
			spec = pkgManagerFlagSpec(cmd)
		} else if cmd == "uv" || cmd == "poetry" {
			spec = pythonPkgFlagSpec
		}
		subs, _ := parseCLISubcommands(u.args, spec, 1)
		if len(subs) > 0 {
			switch subs[0] {
			case "install", "i", "add", "ci", "update", "upgrade":
				return PolicyVerdict{
					Tier:      proto.PolicyTierBAsk,
					RiskLevel: proto.RiskMedium,
					RuleID:    "builtin.tier_b.dep_install",
					AllowAuto: false,
					Reason:    fmt.Sprintf("dependency install (%s %s) requires scoped approval", cmd, subs[0]),
				}
			}
		}
	case "rm":
		return PolicyVerdict{
			Tier:      proto.PolicyTierBAsk,
			RiskLevel: proto.RiskMedium,
			RuleID:    "builtin.tier_b.file_remove",
			AllowAuto: false,
			Reason:    "single-file removal inside workspace requires confirmation",
		}
	}
	return PolicyVerdict{
		Tier:      proto.PolicyTierBAsk,
		RiskLevel: proto.RiskMedium,
		RuleID:    "builtin.tier_b.shell_command",
		AllowAuto: false,
		Reason:    fmt.Sprintf("shell command %q requires scoped approval", cmd),
	}
}

// --- Option-value-aware CLI subcommand parsing ---

type cliFlagSpec struct {
	valueFlags      map[string]bool // e.g. "-C", "--prefix", "-n", "--namespace"
	boolFlags       map[string]bool // e.g. "-q", "--quiet"
	allowPlusPrefix bool            // cargo +toolchain
}

var (
	goFlagSpec = cliFlagSpec{}

	npmFlagSpec = cliFlagSpec{
		valueFlags: map[string]bool{
			"-C": true, "--prefix": true, "--userconfig": true, "--cache": true,
			"--registry": true, "-w": true, "--workspace": true, "--loglevel": true,
			"--script-shell": true, "--color": true, "--location": true,
		},
		boolFlags: map[string]bool{
			"-s": true, "--silent": true, "-q": true, "--quiet": true, "-g": true,
			"--global": true, "--workspaces": true, "-ws": true, "--json": true,
			"--offline": true, "--prefer-offline": true, "--verbose": true, "-d": true,
		},
	}

	pnpmFlagSpec = cliFlagSpec{
		valueFlags: map[string]bool{
			"-C": true, "--dir": true, "-F": true, "--filter": true, "--filter-prod": true,
			"--config": true, "--loglevel": true, "--reporter": true, "--color": true,
			"--store-dir": true, "--virtual-store-dir": true, "--workspace-concurrency": true,
		},
		boolFlags: map[string]bool{
			"-r": true, "--recursive": true, "-w": true, "--workspace-root": true,
			"-s": true, "--silent": true, "-g": true, "--global": true,
			"--stream": true, "--offline": true, "--prefer-offline": true,
			"--aggregate-output": true, "--parallel": true,
		},
	}

	yarnFlagSpec = cliFlagSpec{
		valueFlags: map[string]bool{
			"--cwd": true, "--cache-folder": true, "--modules-folder": true,
			"--registry": true, "--network-timeout": true, "--network-concurrency": true,
			"--use-yarnrc": true, "--preferred-cache-folder": true,
		},
		boolFlags: map[string]bool{
			"-s": true, "--silent": true, "--verbose": true, "--json": true,
			"--offline": true, "--prefer-offline": true, "--non-interactive": true,
			"--no-progress": true, "--frozen-lockfile": true, "--immutable": true,
		},
	}

	bunFlagSpec = cliFlagSpec{
		valueFlags: map[string]bool{
			"--cwd": true, "-c": true, "--config": true, "--env-file": true,
			"--filter": true, "-F": true, "--preload": true, "-r": true,
			"--conditions": true, "--main-fields": true, "--define": true,
		},
		boolFlags: map[string]bool{
			"--silent": true, "--bun": true, "-b": true, "--smol": true,
			"--no-env-file": true, "--watch": true, "--hot": true,
		},
	}

	npxFlagSpec = cliFlagSpec{
		boolFlags: map[string]bool{
			"-y": true, "--yes": true, "--no": true, "--no-install": true,
			"-q": true, "--quiet": true, "--offline": true, "--prefer-offline": true,
		},
	}

	cargoFlagSpec = cliFlagSpec{
		allowPlusPrefix: true,
		valueFlags: map[string]bool{
			"-C": true, "--config": true, "--color": true, "-Z": true,
			"--explain": true, "--manifest-path": true, "--target-dir": true,
			"-j": true, "--jobs": true,
		},
		boolFlags: map[string]bool{
			"-v": true, "-vv": true, "--verbose": true, "-q": true, "--quiet": true,
			"--frozen": true, "--locked": true, "--offline": true,
		},
	}

	kubectlFlagSpec = cliFlagSpec{
		valueFlags: map[string]bool{
			"-n": true, "--namespace": true, "--context": true, "--cluster": true,
			"--user": true, "--kubeconfig": true, "-s": true, "--server": true,
			"--token": true, "--as": true, "--as-group": true, "--as-uid": true,
			"--cache-dir": true, "--certificate-authority": true, "--client-certificate": true,
			"--client-key": true, "--request-timeout": true, "--tls-server-name": true,
			"-v": true, "--v": true, "--vmodule": true, "--profile": true,
			"--profile-output": true, "--log-dir": true,
		},
		boolFlags: map[string]bool{
			"--insecure-skip-tls-verify": true, "--disable-compression": true,
			"--match-server-version": true, "--warnings-as-errors": true,
		},
	}

	helmFlagSpec = cliFlagSpec{
		valueFlags: map[string]bool{
			"-n": true, "--namespace": true, "--kube-context": true, "--kubeconfig": true,
			"--kube-apiserver": true, "--kube-as-user": true, "--kube-as-group": true,
			"--kube-ca-file": true, "--kube-token": true, "--kube-tls-server-name": true,
			"--burst-limit": true, "--qps": true, "--registry-config": true,
			"--repository-cache": true, "--repository-config": true,
		},
		boolFlags: map[string]bool{
			"--debug": true, "--kube-insecure-skip-tls-verify": true,
		},
	}

	dockerFlagSpec = cliFlagSpec{
		valueFlags: map[string]bool{
			"-c": true, "--context": true, "-H": true, "--host": true,
			"--config": true, "-l": true, "--log-level": true,
			"--tlscacert": true, "--tlscert": true, "--tlskey": true,
			"--url": true, "--connection": true, "--identity": true,
			"--root": true, "--runroot": true, "--runtime": true,
			"--storage-driver": true, "--storage-opt": true, "--tmpdir": true,
		},
		boolFlags: map[string]bool{
			"-D": true, "--debug": true, "--tls": true, "--tlsverify": true,
			"--remote": true, "--syslog": true,
		},
	}

	terraformFlagSpec = cliFlagSpec{
		valueFlags: map[string]bool{"-chdir": true},
		boolFlags:  map[string]bool{"-help": true, "-version": true},
	}

	pulumiFlagSpec = cliFlagSpec{
		valueFlags: map[string]bool{
			"-C": true, "--cwd": true, "--color": true, "--profiling": true,
			"--tracing": true, "-s": true, "--stack": true, "--config-file": true,
			"-v": true, "--verbose": true,
		},
		boolFlags: map[string]bool{
			"--emoji": true, "--logflow": true, "--logtostderr": true,
			"--non-interactive": true, "--disable-integrity-checking": true,
		},
	}

	ghFlagSpec = cliFlagSpec{
		valueFlags: map[string]bool{
			"-R": true, "--repo": true, "--hostname": true,
		},
		boolFlags: map[string]bool{
			"--help": true, "-h": true, "--version": true,
		},
	}

	pythonPkgFlagSpec = cliFlagSpec{
		valueFlags: map[string]bool{
			"-C": true, "--directory": true, "--project": true, "--config-file": true,
			"--cache-dir": true, "--python": true, "--color": true,
		},
		boolFlags: map[string]bool{
			"-q": true, "--quiet": true, "-v": true, "-vv": true, "-vvv": true,
			"--verbose": true, "--no-cache": true, "-n": true, "--offline": true,
			"--no-config": true, "--no-interaction": true, "--ansi": true, "--no-ansi": true,
		},
	}

	swiftFlagSpec = cliFlagSpec{
		valueFlags: map[string]bool{
			"--package-path": true, "--scratch-path": true, "--build-path": true,
			"--cache-path": true, "--config-path": true, "--security-path": true,
			"--toolchain": true, "--sdk": true, "--triple": true, "-C": true,
		},
		boolFlags: map[string]bool{"-v": true, "--verbose": true, "-q": true, "--quiet": true},
	}

	ruffFlagSpec = cliFlagSpec{
		valueFlags: map[string]bool{"--config": true},
		boolFlags: map[string]bool{
			"-v": true, "--verbose": true, "-q": true, "--quiet": true,
			"-s": true, "--silent": true, "--isolated": true, "--no-cache": true,
		},
	}

	genericPkgFlagSpec = cliFlagSpec{
		valueFlags: map[string]bool{"-C": true, "--config-file": true, "--directory": true},
		boolFlags:  map[string]bool{"-q": true, "--quiet": true, "-v": true, "--verbose": true},
	}
)

func pkgManagerFlagSpec(cmd string) cliFlagSpec {
	switch cmd {
	case "npm":
		return npmFlagSpec
	case "pnpm":
		return pnpmFlagSpec
	case "yarn":
		return yarnFlagSpec
	case "bun":
		return bunFlagSpec
	default:
		return genericPkgFlagSpec
	}
}

func parseCLISubcommands(args []string, spec cliFlagSpec, max int) (subs []string, hasUnknownPreFlag bool) {
	for i := 0; i < len(args) && len(subs) < max; i++ {
		a := args[i]
		if a == "--" {
			for j := i + 1; j < len(args) && len(subs) < max; j++ {
				subs = append(subs, strings.ToLower(args[j]))
			}
			return subs, hasUnknownPreFlag
		}
		if len(subs) == 0 && spec.allowPlusPrefix && strings.HasPrefix(a, "+") && len(a) > 1 {
			continue
		}
		if strings.HasPrefix(a, "--") {
			if eq := strings.IndexByte(a, '='); eq > 0 {
				name := a[:eq]
				if !spec.valueFlags[name] && !spec.boolFlags[name] {
					hasUnknownPreFlag = true
				}
				continue
			}
			if spec.valueFlags[a] {
				i++ // consume option value
				continue
			}
			if spec.boolFlags[a] {
				continue
			}
			hasUnknownPreFlag = true
			continue
		}
		if strings.HasPrefix(a, "-") && len(a) > 1 {
			if eq := strings.IndexByte(a, '='); eq > 0 {
				name := a[:eq]
				if !spec.valueFlags[name] && !spec.boolFlags[name] {
					hasUnknownPreFlag = true
				}
				continue
			}
			if spec.valueFlags[a] {
				i++ // consume option value
				continue
			}
			if spec.boolFlags[a] {
				continue
			}
			// Attached short flag value like -nprod or -Cdir.
			if len(a) > 2 && spec.valueFlags[a[:2]] {
				continue
			}
			hasUnknownPreFlag = true
			continue
		}
		subs = append(subs, strings.ToLower(a))
	}
	return subs, hasUnknownPreFlag
}

func matchSubcommandOrFallback(args []string, spec cliFlagSpec, max int, targets ...string) bool {
	subs, unknown := parseCLISubcommands(args, spec, max)
	if len(subs) > 0 {
		for _, t := range targets {
			if subs[0] == t {
				return true
			}
		}
	}
	if unknown {
		return containsAnyTokenFold(args, targets...)
	}
	return false
}

func containsAnyTokenFold(args []string, targets ...string) bool {
	for _, a := range args {
		if strings.HasPrefix(a, "-") {
			continue
		}
		low := strings.ToLower(a)
		for _, t := range targets {
			if low == t {
				return true
			}
		}
	}
	return false
}

func containsOrderedSubcommands(args []string, first, second string) bool {
	seenFirst := false
	for _, a := range args {
		if strings.HasPrefix(a, "-") {
			continue
		}
		low := strings.ToLower(a)
		if !seenFirst {
			if low == first {
				seenFirst = true
			}
			continue
		}
		if low == second {
			return true
		}
	}
	return false
}

// --- Shell tokenization & parsing (quote-aware, ASCII-whitespace safe) ---

type shellToken struct {
	value             string
	hasUnquotedDollar bool
}

type shellSegment struct {
	tokens            []shellToken
	redirectTargets   []string
	inputRedirTargets []string
	hasInputRedir     bool
	hasHereDoc        bool
}

type parsedShell struct {
	segments         []shellSegment
	operators        []string
	hasCmdSubst      bool
	hasUnsafeQuoting bool
	hasSubshell      bool
}

func isASCIIShellSpace(c byte) bool {
	return c == ' ' || c == '\t' || c == '\n' || c == '\r'
}

func parseShellCommand(src string) (parsedShell, error) {
	var out parsedShell
	var cur shellSegment
	var tok strings.Builder
	inTok := false
	tokUnquotedDollar := false
	inSingle := false
	inDouble := false
	const (
		redirNone = iota
		redirOut
		redirIn
		redirHere
	)
	expectRedir := redirNone

	flushToken := func() {
		if !inTok {
			return
		}
		word := tok.String()
		hasDollar := tokUnquotedDollar
		tok.Reset()
		inTok = false
		tokUnquotedDollar = false
		switch expectRedir {
		case redirOut:
			cur.redirectTargets = append(cur.redirectTargets, word)
			expectRedir = redirNone
			return
		case redirIn:
			cur.inputRedirTargets = append(cur.inputRedirTargets, word)
			cur.hasInputRedir = true
			expectRedir = redirNone
			return
		case redirHere:
			cur.hasHereDoc = true
			cur.hasInputRedir = true
			expectRedir = redirNone
			return
		}
		cur.tokens = append(cur.tokens, shellToken{value: word, hasUnquotedDollar: hasDollar})
	}
	flushSegment := func(op string) {
		flushToken()
		if len(cur.tokens) > 0 || len(cur.redirectTargets) > 0 || cur.hasInputRedir || cur.hasHereDoc {
			out.segments = append(out.segments, cur)
			cur = shellSegment{}
		}
		if op != "" {
			out.operators = append(out.operators, op)
		}
	}

	n := len(src)
	for i := 0; i < n; i++ {
		c := src[i]
		if inSingle {
			if c == '\'' {
				inSingle = false
				continue
			}
			tok.WriteByte(c)
			inTok = true
			continue
		}
		if inDouble {
			if c == '\\' && i+1 < n {
				i++
				tok.WriteByte(src[i])
				inTok = true
				continue
			}
			if c == '"' {
				inDouble = false
				continue
			}
			if c == '`' || (c == '$' && i+1 < n && src[i+1] == '(') {
				out.hasCmdSubst = true
			}
			if c == '$' {
				tokUnquotedDollar = true
			}
			tok.WriteByte(c)
			inTok = true
			continue
		}

		// Unquoted state (strictly ASCII byte checks; never pass raw bytes to unicode.IsSpace!).
		if c == '\\' {
			if i+1 >= n {
				return parsedShell{}, fmt.Errorf("dangling escape at end of command")
			}
			i++
			tok.WriteByte(src[i])
			inTok = true
			continue
		}
		if c == '$' && i+1 < n && (src[i+1] == '\'' || src[i+1] == '"') {
			out.hasUnsafeQuoting = true
			return out, nil
		}
		if c == '\'' {
			inSingle = true
			inTok = true
			continue
		}
		if c == '"' {
			inDouble = true
			inTok = true
			continue
		}
		if c == '`' {
			out.hasCmdSubst = true
			tok.WriteByte(c)
			inTok = true
			continue
		}
		if (c == '$' || c == '<' || c == '>') && i+1 < n && src[i+1] == '(' {
			out.hasCmdSubst = true
			tok.WriteByte(c)
			inTok = true
			continue
		}
		if c == '(' || c == ')' {
			out.hasSubshell = true
			return out, nil
		}
		if c == '$' {
			tokUnquotedDollar = true
			tok.WriteByte(c)
			inTok = true
			continue
		}
		if isASCIIShellSpace(c) {
			flushToken()
			continue
		}
		if c == ';' {
			if expectRedir != redirNone {
				return parsedShell{}, fmt.Errorf("missing redirection target before ';'")
			}
			flushSegment(";")
			continue
		}
		if c == '&' {
			if i+1 < n && src[i+1] == '&' {
				if expectRedir != redirNone {
					return parsedShell{}, fmt.Errorf("missing redirection target before '&&'")
				}
				flushSegment("&&")
				i++
				continue
			}
			if i+1 < n && src[i+1] == '>' {
				flushToken()
				i++
				if i+1 < n && src[i+1] == '>' {
					i++
				}
				expectRedir = redirOut
				continue
			}
			if expectRedir != redirNone {
				return parsedShell{}, fmt.Errorf("missing redirection target before '&'")
			}
			flushSegment("&")
			continue
		}
		if c == '|' {
			if expectRedir != redirNone {
				return parsedShell{}, fmt.Errorf("missing redirection target before '|'")
			}
			if i+1 < n && src[i+1] == '|' {
				flushSegment("||")
				i++
				continue
			}
			if i+1 < n && src[i+1] == '&' {
				flushSegment("|&")
				i++
				continue
			}
			flushSegment("|")
			continue
		}
		if c == '>' {
			if inTok && isAllDigits(tok.String()) {
				tok.Reset()
				inTok = false
				tokUnquotedDollar = false
			} else {
				flushToken()
			}
			// Ignore pure fd duplication like 2>&1 or 2>&- (does not write a file).
			if i+1 < n && src[i+1] == '&' {
				j := i + 2
				for j < n && src[j] >= '0' && src[j] <= '9' {
					j++
				}
				if j > i+2 && (j == n || isASCIIShellSpace(src[j]) || src[j] == ';' || src[j] == '|' || src[j] == '&') {
					i = j - 1
					continue
				}
				if i+2 < n && src[i+2] == '-' {
					i += 2
					continue
				}
			}
			if i+1 < n && (src[i+1] == '>' || src[i+1] == '|') {
				i++
			}
			expectRedir = redirOut
			continue
		}
		if c == '<' {
			if inTok && isAllDigits(tok.String()) {
				tok.Reset()
				inTok = false
				tokUnquotedDollar = false
			} else {
				flushToken()
			}
			if i+1 < n && src[i+1] == '>' {
				i++
				expectRedir = redirOut
				continue
			}
			if i+2 < n && src[i+1] == '<' && src[i+2] == '<' {
				i += 2
				expectRedir = redirHere
				continue
			}
			if i+1 < n && src[i+1] == '<' {
				i++
				if i+1 < n && src[i+1] == '-' {
					i++
				}
				expectRedir = redirHere
				continue
			}
			if i+1 < n && src[i+1] == '&' {
				j := i + 2
				for j < n && (src[j] >= '0' && src[j] <= '9' || src[j] == '-') {
					j++
				}
				i = j - 1
				continue
			}
			expectRedir = redirIn
			continue
		}
		tok.WriteByte(c)
		inTok = true
	}

	if inSingle || inDouble {
		return parsedShell{}, fmt.Errorf("unterminated quote")
	}
	flushToken()
	if expectRedir != redirNone {
		return parsedShell{}, fmt.Errorf("missing redirection target")
	}
	if len(cur.tokens) > 0 || len(cur.redirectTargets) > 0 || cur.hasInputRedir || cur.hasHereDoc {
		out.segments = append(out.segments, cur)
	}
	return out, nil
}

type unwrappedCmd struct {
	envKeys               []string
	wrapperWriteTargets   []string
	cmd                   string
	cmdHasUnquotedDollar  bool
	args                  []string
	sawPrivilege          bool
	sawXargs              bool
	sawEnvSplit           bool
	sawExec               bool
	sawSource             bool
	sawCompound           bool
	compoundToken         string
	sawUnknownWrapperFlag bool
	unknownFlag           string
}

var (
	envValueFlags = map[string]bool{
		"-u": true, "--unset": true, "-C": true, "--chdir": true, "-P": true,
		"-a": true, "--argv0": true, "--default-signal": true,
		"--ignore-signal": true, "--block-signal": true,
	}
	envBoolFlags = map[string]bool{
		"-i": true, "--ignore-environment": true, "-0": true, "--null": true,
		"-v": true, "--debug": true,
	}
	xargsValueFlags = map[string]bool{
		"-a": true, "--arg-file": true, "-d": true, "--delimiter": true,
		"-E": true, "--eof": true, "-I": true, "--replace": true,
		"-J": true, "-L": true, "--max-lines": true, "-n": true, "--max-args": true,
		"-P": true, "--max-procs": true, "-R": true, "-S": true,
		"-s": true, "--max-chars": true, "--process-slot-var": true,
		"-e": true, "-l": true,
	}
	xargsBoolFlags = map[string]bool{
		"-0": true, "--null": true, "-o": true, "--open-tty": true,
		"-p": true, "--interactive": true, "-r": true, "--no-run-if-empty": true,
		"-t": true, "--verbose": true, "-x": true, "--exit": true,
		"--show-limits": true, "-i": true,
	}
	compoundKeywords = map[string]bool{
		"coproc": true, "if": true, "then": true, "else": true, "elif": true, "fi": true,
		"while": true, "until": true, "for": true, "select": true, "case": true,
		"do": true, "done": true, "function": true, "{": true, "}": true,
	}
)

func tokenValues(toks []shellToken) []string {
	out := make([]string, len(toks))
	for i, t := range toks {
		out[i] = t.value
	}
	return out
}

func unwrapSegment(tokens []shellToken) unwrappedCmd {
	var res unwrappedCmd
	i := 0
	for i < len(tokens) {
		t := tokens[i].value
		if key, ok := parseEnvAssignment(t); ok {
			res.envKeys = append(res.envKeys, key)
			i++
			continue
		}
		if t == "!" {
			i++
			continue
		}
		if t == "." || t == "source" {
			res.sawSource = true
			res.cmd = t
			res.args = tokenValues(tokens[i+1:])
			return res
		}
		if compoundKeywords[t] {
			res.sawCompound = true
			res.compoundToken = t
			res.cmd = t
			res.args = tokenValues(tokens[i+1:])
			return res
		}

		base := strings.ToLower(filepath.Base(t))
		switch base {
		case "builtin":
			i++
			if i < len(tokens) && tokens[i].value == "--" {
				i++
			}
			continue
		case "command":
			i++
			for i < len(tokens) {
				v := tokens[i].value
				if v == "--" {
					i++
					break
				}
				if !strings.HasPrefix(v, "-") || v == "-" {
					break
				}
				if v == "-p" || v == "-v" || v == "-V" || isShortClusterOnly(v, "pvV") {
					i++
					continue
				}
				res.sawUnknownWrapperFlag = true
				res.unknownFlag = v
				return res
			}
			continue
		case "nohup":
			i++
			if i < len(tokens) && tokens[i].value == "--" {
				i++
			}
			continue
		case "exec":
			res.sawExec = true
			i++
			for i < len(tokens) {
				v := tokens[i].value
				if v == "--" {
					i++
					break
				}
				if !strings.HasPrefix(v, "-") || v == "-" {
					break
				}
				if v == "-a" && i+1 < len(tokens) {
					i += 2
					continue
				}
				if isShortClusterOnly(v, "cl") {
					i++
					continue
				}
				res.sawUnknownWrapperFlag = true
				res.unknownFlag = v
				return res
			}
			continue
		case "time":
			i++
			for i < len(tokens) {
				v := tokens[i].value
				if v == "--" {
					i++
					break
				}
				if !strings.HasPrefix(v, "-") || v == "-" {
					break
				}
				switch {
				case v == "-o" || v == "--output":
					if i+1 < len(tokens) {
						res.wrapperWriteTargets = append(res.wrapperWriteTargets, tokens[i+1].value)
						i += 2
						continue
					}
					res.sawUnknownWrapperFlag = true
					res.unknownFlag = v
					return res
				case strings.HasPrefix(v, "--output="):
					res.wrapperWriteTargets = append(res.wrapperWriteTargets, strings.TrimPrefix(v, "--output="))
					i++
					continue
				case v == "-f" || v == "--format":
					if i+1 < len(tokens) {
						i += 2
						continue
					}
					res.sawUnknownWrapperFlag = true
					res.unknownFlag = v
					return res
				case strings.HasPrefix(v, "--format="):
					i++
					continue
				case v == "--portability" || v == "--verbose" || v == "--append" || v == "--quiet" || isShortClusterOnly(v, "plhvaq"):
					i++
					continue
				default:
					res.sawUnknownWrapperFlag = true
					res.unknownFlag = v
					return res
				}
			}
			continue
		case "env":
			i++
			for i < len(tokens) {
				v := tokens[i].value
				if v == "--" {
					i++
					break
				}
				if v == "-" {
					i++
					continue
				}
				if strings.HasPrefix(v, "--") {
					name := v
					hasEq := false
					if eq := strings.IndexByte(v, '='); eq > 0 {
						name = v[:eq]
						hasEq = true
					}
					if name == "--split-string" {
						res.sawEnvSplit = true
						return res
					}
					if envValueFlags[name] {
						if hasEq {
							i++
						} else if i+1 < len(tokens) {
							i += 2
						} else {
							res.sawUnknownWrapperFlag = true
							res.unknownFlag = v
							return res
						}
						continue
					}
					if envBoolFlags[name] && !hasEq {
						i++
						continue
					}
					res.sawUnknownWrapperFlag = true
					res.unknownFlag = v
					return res
				}
				if strings.HasPrefix(v, "-") {
					// Scan every char in short flag cluster so -iS, -vS, -Sfoo are caught.
					consumed := false
					for k := 1; k < len(v); k++ {
						ch := v[k]
						if ch == 'S' {
							res.sawEnvSplit = true
							return res
						}
						sf := "-" + string(ch)
						if envValueFlags[sf] {
							if k == len(v)-1 {
								if i+1 >= len(tokens) {
									res.sawUnknownWrapperFlag = true
									res.unknownFlag = v
									return res
								}
								i += 2
							} else {
								// Remaining bytes of cluster are the attached argument.
								i++
							}
							consumed = true
							break
						}
						if !envBoolFlags[sf] {
							res.sawUnknownWrapperFlag = true
							res.unknownFlag = v
							return res
						}
					}
					if !consumed {
						i++
					}
					continue
				}
				if key, ok := parseEnvAssignment(v); ok {
					res.envKeys = append(res.envKeys, key)
					i++
					continue
				}
				break
			}
			continue
		case "nice":
			i++
			for i < len(tokens) {
				v := tokens[i].value
				if v == "--" {
					i++
					break
				}
				if !strings.HasPrefix(v, "-") || v == "-" {
					break
				}
				switch {
				case v == "-n" || v == "--adjustment":
					if i+1 >= len(tokens) {
						res.sawUnknownWrapperFlag = true
						res.unknownFlag = v
						return res
					}
					i += 2
				case strings.HasPrefix(v, "--adjustment="):
					i++
				case strings.HasPrefix(v, "-n") && len(v) > 2:
					i++
				case isAllDigits(strings.TrimPrefix(strings.TrimPrefix(v, "-"), "-")):
					i++
				default:
					res.sawUnknownWrapperFlag = true
					res.unknownFlag = v
					return res
				}
			}
			continue
		case "timeout":
			i++
			for i < len(tokens) {
				v := tokens[i].value
				if v == "--" {
					i++
					break
				}
				if !strings.HasPrefix(v, "-") || v == "-" {
					break
				}
				switch {
				case v == "-k" || v == "--kill-after" || v == "-s" || v == "--signal":
					if i+1 >= len(tokens) {
						res.sawUnknownWrapperFlag = true
						res.unknownFlag = v
						return res
					}
					i += 2
				case strings.HasPrefix(v, "--kill-after=") || strings.HasPrefix(v, "--signal="):
					i++
				case (strings.HasPrefix(v, "-k") || strings.HasPrefix(v, "-s")) && len(v) > 2:
					i++
				case v == "--preserve-status" || v == "--foreground" || v == "-v" || v == "--verbose":
					i++
				default:
					res.sawUnknownWrapperFlag = true
					res.unknownFlag = v
					return res
				}
			}
			if i < len(tokens) {
				i++ // skip duration argument
			}
			continue
		case "xargs":
			res.sawXargs = true
			i++
			for i < len(tokens) {
				v := tokens[i].value
				if v == "--" {
					i++
					break
				}
				if !strings.HasPrefix(v, "-") || v == "-" {
					break
				}
				if strings.HasPrefix(v, "--") {
					name := v
					hasEq := false
					if eq := strings.IndexByte(v, '='); eq > 0 {
						name = v[:eq]
						hasEq = true
					}
					if xargsValueFlags[name] {
						if hasEq {
							i++
						} else if i+1 < len(tokens) {
							i += 2
						} else {
							res.sawUnknownWrapperFlag = true
							res.unknownFlag = v
							return res
						}
						continue
					}
					if xargsBoolFlags[name] && !hasEq {
						i++
						continue
					}
					res.sawUnknownWrapperFlag = true
					res.unknownFlag = v
					return res
				}
				if xargsValueFlags[v] {
					if i+1 >= len(tokens) {
						res.sawUnknownWrapperFlag = true
						res.unknownFlag = v
						return res
					}
					i += 2
					continue
				}
				if len(v) > 2 && xargsValueFlags[v[:2]] {
					i++
					continue
				}
				// Short bool cluster (possibly ending in a value flag like -0n 1).
				consumed := false
				for k := 1; k < len(v); k++ {
					sf := "-" + string(v[k])
					if xargsValueFlags[sf] {
						if k == len(v)-1 {
							if i+1 >= len(tokens) {
								res.sawUnknownWrapperFlag = true
								res.unknownFlag = v
								return res
							}
							i += 2
						} else {
							i++
						}
						consumed = true
						break
					}
					if !xargsBoolFlags[sf] {
						res.sawUnknownWrapperFlag = true
						res.unknownFlag = v
						return res
					}
				}
				if !consumed {
					i++
				}
			}
			continue
		case "sudo", "doas", "pkexec":
			res.sawPrivilege = true
			res.cmd = t
			res.args = tokenValues(tokens[i+1:])
			return res
		}
		res.cmd = t
		res.cmdHasUnquotedDollar = tokens[i].hasUnquotedDollar
		res.args = tokenValues(tokens[i+1:])
		return res
	}
	return res
}

func isShortClusterOnly(tok, allowed string) bool {
	if !strings.HasPrefix(tok, "-") || strings.HasPrefix(tok, "--") || len(tok) < 2 {
		return false
	}
	for i := 1; i < len(tok); i++ {
		if !strings.ContainsRune(allowed, rune(tok[i])) {
			return false
		}
	}
	return true
}

func parseEnvAssignment(tok string) (string, bool) {
	eq := strings.IndexByte(tok, '=')
	if eq <= 0 {
		return "", false
	}
	key := tok[:eq]
	for i, r := range key {
		if i == 0 && !(unicode.IsLetter(r) || r == '_') {
			return "", false
		}
		if !(unicode.IsLetter(r) || unicode.IsDigit(r) || r == '_') {
			return "", false
		}
	}
	return key, true
}

func parseGitSubcommand(args []string) (sub string, rest []string, hasInlineConfig bool) {
	for i := 0; i < len(args); i++ {
		a := args[i]
		if a == "-c" || a == "--config-env" {
			hasInlineConfig = true
			i++
			continue
		}
		if strings.HasPrefix(a, "-c") && len(a) > 2 {
			hasInlineConfig = true
			continue
		}
		if a == "--exec-path" {
			hasInlineConfig = true
			i++
			continue
		}
		if strings.HasPrefix(a, "--exec-path=") || strings.HasPrefix(a, "--config-env=") {
			hasInlineConfig = true
			continue
		}
		if a == "-C" || a == "--git-dir" || a == "--work-tree" || a == "--namespace" || a == "--super-prefix" || a == "--list-cmds" {
			i++
			continue
		}
		if strings.HasPrefix(a, "-") {
			continue
		}
		return strings.ToLower(a), args[i+1:], hasInlineConfig
	}
	return "", nil, hasInlineConfig
}

func isReadOnlyGitBranch(rest []string) bool {
	for i := 0; i < len(rest); i++ {
		a := rest[i]
		switch a {
		case "-a", "--all", "-r", "--remotes", "-v", "-vv", "--verbose",
			"-l", "--list", "--show-current", "--merged", "--no-merged",
			"--abbrev", "--no-abbrev", "--color", "--no-color", "-q", "--quiet":
			continue
		case "--contains", "--no-contains", "--points-at", "--sort", "--format":
			i++
			continue
		}
		if strings.HasPrefix(a, "--sort=") || strings.HasPrefix(a, "--format=") ||
			strings.HasPrefix(a, "--contains=") || strings.HasPrefix(a, "--no-contains=") ||
			strings.HasPrefix(a, "--points-at=") || strings.HasPrefix(a, "--color=") ||
			strings.HasPrefix(a, "--abbrev=") {
			continue
		}
		return false
	}
	return true
}

func isDownloaderCmd(cmd string) bool {
	switch strings.ToLower(filepath.Base(cmd)) {
	case "curl", "wget", "fetch", "http", "xh":
		return true
	default:
		return false
	}
}

func isNetworkTransferCmd(cmd string) bool {
	switch strings.ToLower(filepath.Base(cmd)) {
	case "curl", "wget", "fetch", "http", "xh", "scp", "sftp", "rsync",
		"nc", "netcat", "ncat", "socat", "ftp", "lftp", "telnet",
		"aws", "gsutil", "az":
		return true
	default:
		return false
	}
}

func isSensitivePipeSource(left unwrappedCmd, inputRedirTargets []string) bool {
	base := strings.ToLower(filepath.Base(left.cmd))
	switch base {
	case "env", "printenv", "security", "export":
		return true
	}
	if anySecretArg(inputRedirTargets) {
		return true
	}
	for _, a := range left.args {
		if argReferencesSecretPath(a) || argReferencesSecretEnvVar(a) {
			return true
		}
	}
	return false
}

func checkSecretExfilTierC(cmd string, args, inputRedirTargets []string) (PolicyVerdict, bool) {
	if !isNetworkTransferCmd(cmd) {
		return PolicyVerdict{}, false
	}
	for _, t := range inputRedirTargets {
		if isSecretOrShadowPath(t) {
			return tierC(proto.RiskCritical, "builtin.tier_c.secret_exfiltration", fmt.Sprintf("network command %s reading sensitive path %q requires explicit approval", cmd, t))
		}
	}
	for _, a := range args {
		if argReferencesSecretPath(a) {
			return tierC(proto.RiskCritical, "builtin.tier_c.secret_exfiltration", fmt.Sprintf("network command %s referencing sensitive secret/key path requires explicit approval", cmd))
		}
		if argReferencesSecretEnvVar(a) {
			return tierC(proto.RiskCritical, "builtin.tier_c.secret_exfiltration", fmt.Sprintf("network command %s referencing sensitive credential environment variable requires explicit approval", cmd))
		}
	}
	return PolicyVerdict{}, false
}

func isSecretOrShadowPath(raw string) bool {
	if isSecretPath(raw) {
		return true
	}
	norm := strings.ToLower(path.Clean(strings.ReplaceAll(strings.TrimSpace(raw), "\\", "/")))
	return norm == "/etc/shadow" || norm == "/etc/gshadow" || norm == "/etc/master.passwd"
}

func argReferencesSecretPath(raw string) bool {
	a := strings.TrimSpace(raw)
	if a == "" {
		return false
	}
	checkCand := func(cand string) bool {
		c := strings.TrimSpace(strings.Trim(cand, `"'`))
		if c == "" {
			return false
		}
		if idx := strings.IndexByte(c, ';'); idx > 0 {
			c = strings.TrimSpace(c[:idx])
		}
		c = strings.TrimLeft(c, "@<")
		if c == "" {
			return false
		}
		return isSecretOrShadowPath(c)
	}
	if checkCand(a) {
		return true
	}
	if idx := strings.IndexByte(a, '@'); idx >= 0 && idx+1 < len(a) {
		if checkCand(a[idx+1:]) {
			return true
		}
	}
	if idx := strings.IndexByte(a, '='); idx >= 0 && idx+1 < len(a) {
		val := a[idx+1:]
		if checkCand(val) {
			return true
		}
		if at := strings.IndexByte(val, '@'); at >= 0 && at+1 < len(val) && checkCand(val[at+1:]) {
			return true
		}
	}
	if len(a) > 2 && a[0] == '-' && a[1] != '-' {
		switch a[1] {
		case 'd', 'F', 'T', 'K', 'E', 'b', 'c':
			if checkCand(a[2:]) {
				return true
			}
		}
	}
	if !strings.Contains(a, "://") {
		if idx := strings.IndexByte(a, ':'); idx > 0 && idx+1 < len(a) {
			if checkCand(a[idx+1:]) {
				return true
			}
		}
	}
	return false
}

func argReferencesSecretEnvVar(raw string) bool {
	for i := 0; i < len(raw); i++ {
		if raw[i] != '$' {
			continue
		}
		j := i + 1
		if j < len(raw) && raw[j] == '{' {
			j++
		}
		start := j
		for j < len(raw) {
			c := raw[j]
			if (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '_' {
				j++
			} else {
				break
			}
		}
		if j > start {
			name := strings.ToUpper(raw[start:j])
			for _, kw := range []string{
				"SECRET", "TOKEN", "PASSWORD", "PASSWD", "PRIVATE_KEY",
				"API_KEY", "ACCESS_KEY", "AUTH_KEY", "CREDENTIAL",
				"SIGNING_KEY", "SESSION_KEY", "NETRC",
			} {
				if strings.Contains(name, kw) {
					return true
				}
			}
		}
		if j > i {
			i = j - 1
		}
	}
	return false
}

func shellReadsSecretOrKeychain(cmd string) bool {
	parsed, err := parseShellCommand(cmd)
	if err != nil {
		return false
	}
	for _, seg := range parsed.segments {
		if anySecretArg(seg.inputRedirTargets) {
			return true
		}
		u := unwrapSegment(seg.tokens)
		base := strings.ToLower(filepath.Base(u.cmd))
		if base == "security" {
			return true
		}
		for _, a := range u.args {
			if argReferencesSecretPath(a) {
				return true
			}
		}
	}
	return false
}

func checkDestructiveDBTierC(cmd string, args []string) (PolicyVerdict, bool) {
	switch cmd {
	case "dropdb", "dropuser":
		return tierC(proto.RiskCritical, "builtin.tier_c.db_destructive", fmt.Sprintf("destructive database command %s requires explicit approval", cmd))
	case "mysqladmin":
		for _, a := range args {
			if strings.EqualFold(a, "drop") {
				return tierC(proto.RiskCritical, "builtin.tier_c.db_destructive", "mysqladmin drop requires explicit approval")
			}
		}
	case "redis-cli", "valkey-cli":
		for _, a := range args {
			low := strings.ToLower(strings.TrimSpace(a))
			if low == "flushall" || low == "flushdb" {
				return tierC(proto.RiskCritical, "builtin.tier_c.db_destructive", fmt.Sprintf("%s %s requires explicit approval", cmd, a))
			}
		}
	case "mongosh", "mongo":
		for _, a := range args {
			low := strings.ToLower(a)
			if strings.Contains(low, "dropdatabase") || strings.Contains(low, ".drop(") {
				return tierC(proto.RiskCritical, "builtin.tier_c.db_destructive", fmt.Sprintf("destructive %s drop operation requires explicit approval", cmd))
			}
		}
	case "psql", "mysql", "mariadb", "sqlite3", "sqlcmd", "clickhouse-client",
		"cockroach", "duckdb", "usql", "pgcli", "mycli", "cqlsh", "snowsql", "bq":
		if cmd == "bq" {
			for _, a := range args {
				if strings.HasPrefix(a, "-") {
					continue
				}
				if strings.EqualFold(a, "rm") {
					return tierC(proto.RiskCritical, "builtin.tier_c.db_destructive", "bq rm requires explicit approval")
				}
				break
			}
		}
		for _, a := range args {
			if containsDestructiveSQL(a) {
				return tierC(proto.RiskCritical, "builtin.tier_c.db_destructive", fmt.Sprintf("destructive SQL via %s requires explicit approval", cmd))
			}
		}
		if len(args) > 1 && containsDestructiveSQL(strings.Join(args, " ")) {
			return tierC(proto.RiskCritical, "builtin.tier_c.db_destructive", fmt.Sprintf("destructive SQL via %s requires explicit approval", cmd))
		}
	case "drop":
		if len(args) > 0 {
			switch strings.ToUpper(strings.TrimSpace(args[0])) {
			case "DATABASE", "SCHEMA", "TABLE", "KEYSPACE", "CLUSTER", "TABLESPACE", "OWNED", "ALL", "TEMPORARY", "EXTERNAL":
				return tierC(proto.RiskCritical, "builtin.tier_c.db_destructive", "destructive SQL DROP requires explicit approval")
			}
		}
	case "truncate":
		if len(args) > 0 && strings.EqualFold(strings.TrimSpace(args[0]), "table") {
			return tierC(proto.RiskCritical, "builtin.tier_c.db_destructive", "destructive SQL TRUNCATE TABLE requires explicit approval")
		}
	case "prisma":
		if isDestructivePrismaArgs(args) {
			return tierC(proto.RiskCritical, "builtin.tier_c.db_destructive", "destructive prisma reset requires explicit approval")
		}
	case "npx", "bunx", "pnpm", "yarn":
		if containsAnyTokenFold(args, "prisma") && isDestructivePrismaArgs(args) {
			return tierC(proto.RiskCritical, "builtin.tier_c.db_destructive", "destructive prisma reset requires explicit approval")
		}
		if containsAnyTokenFold(args, "drizzle-kit") && containsAnyTokenFold(args, "drop") {
			return tierC(proto.RiskCritical, "builtin.tier_c.db_destructive", "drizzle-kit drop requires explicit approval")
		}
	case "drizzle-kit":
		if containsAnyTokenFold(args, "drop") {
			return tierC(proto.RiskCritical, "builtin.tier_c.db_destructive", "drizzle-kit drop requires explicit approval")
		}
	case "supabase":
		if containsOrderedSubcommands(args, "db", "reset") {
			return tierC(proto.RiskCritical, "builtin.tier_c.db_destructive", "supabase db reset requires explicit approval")
		}
	case "rails", "rake", "bundle":
		for _, a := range args {
			switch strings.ToLower(a) {
			case "db:drop", "db:drop:all", "db:reset", "db:purge", "db:schema:load":
				return tierC(proto.RiskCritical, "builtin.tier_c.db_destructive", fmt.Sprintf("destructive database task %s requires explicit approval", a))
			}
		}
	case "django-admin":
		if containsAnyTokenFold(args, "flush") {
			return tierC(proto.RiskCritical, "builtin.tier_c.db_destructive", "django-admin flush requires explicit approval")
		}
	case "php":
		if containsAnyTokenFold(args, "artisan") && (containsAnyTokenFold(args, "migrate:fresh") || containsAnyTokenFold(args, "db:wipe")) {
			return tierC(proto.RiskCritical, "builtin.tier_c.db_destructive", "destructive artisan database command requires explicit approval")
		}
	default:
		if isPythonBinary(cmd) && containsAnyTokenFold(args, "manage.py") && containsAnyTokenFold(args, "flush") {
			return tierC(proto.RiskCritical, "builtin.tier_c.db_destructive", "manage.py flush requires explicit approval")
		}
	}
	return PolicyVerdict{}, false
}

func isDestructivePrismaArgs(args []string) bool {
	return containsOrderedSubcommands(args, "migrate", "reset") || containsAnyTokenFold(args, "--force-reset")
}

// containsDestructiveSQL tokenizes SQL input in linear time (skipping /*...*/ comments)
// and detects catastrophic DROP / TRUNCATE statements without backtracking regexes.
func containsDestructiveSQL(raw string) bool {
	const maxScanBytes = 32 * 1024
	if len(raw) > maxScanBytes {
		return true // fail closed on unexpectedly massive SQL argument
	}
	var tokens []string
	var cur strings.Builder
	flush := func() {
		if cur.Len() > 0 {
			tokens = append(tokens, cur.String())
			cur.Reset()
		}
	}
	for i := 0; i < len(raw); i++ {
		if raw[i] == '/' && i+1 < len(raw) && raw[i+1] == '*' {
			flush()
			i += 2
			for i+1 < len(raw) && !(raw[i] == '*' && raw[i+1] == '/') {
				i++
			}
			i++ // skip '/'
			continue
		}
		c := raw[i]
		if c >= 'a' && c <= 'z' {
			cur.WriteByte(c - 'a' + 'A')
		} else if (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_' {
			cur.WriteByte(c)
		} else {
			flush()
		}
	}
	flush()
	for i := 0; i < len(tokens); i++ {
		switch tokens[i] {
		case "DROP":
			if i+1 < len(tokens) {
				switch tokens[i+1] {
				case "DATABASE", "SCHEMA", "TABLE", "KEYSPACE", "CLUSTER", "TABLESPACE", "OWNED", "ALL":
					return true
				case "TEMPORARY", "EXTERNAL":
					if i+2 < len(tokens) && tokens[i+2] == "TABLE" {
						return true
					}
				}
			}
		case "TRUNCATE":
			if i+1 < len(tokens) {
				next := tokens[i+1]
				if next == "TABLE" || (next != "" && next[0] >= 'A' && next[0] <= 'Z') {
					return true
				}
			}
		}
	}
	return false
}

func isPosixShell(cmd string) bool {
	switch strings.ToLower(filepath.Base(cmd)) {
	case "sh", "bash", "zsh", "dash", "ksh", "ash", "fish":
		return true
	default:
		return false
	}
}

func isPythonBinary(base string) bool {
	if base == "python" || base == "python2" || base == "python3" {
		return true
	}
	if !strings.HasPrefix(base, "python") {
		return false
	}
	suffix := base[len("python"):]
	for i := 0; i < len(suffix); i++ {
		if !(suffix[i] >= '0' && suffix[i] <= '9' || suffix[i] == '.') {
			return false
		}
	}
	return len(suffix) > 0
}

func isShellOrInterpreter(cmd string) bool {
	b := strings.ToLower(filepath.Base(cmd))
	if isPosixShell(b) || isPythonBinary(b) {
		return true
	}
	switch b {
	case "perl", "ruby", "node", "deno", "bun", "php", "pwsh", "powershell", "osascript", "lua", "luajit", "sudo", "su", "doas":
		return true
	default:
		return false
	}
}

func isInlineInterpreterTierC(cmd string, args []string, hasRedirectedScript bool) bool {
	if isPythonBinary(cmd) {
		return hasRedirectedScript || hasPythonDashC(args)
	}
	switch cmd {
	case "node", "bun":
		return hasRedirectedScript || hasShortOrLongFlagBeforeOperand(args, map[string]bool{"-r": true, "--require": true, "--import": true, "--env-file": true, "--conditions": true, "-C": true, "--cwd": true, "--config": true}, 'e', "--eval") ||
			hasShortOrLongFlagBeforeOperand(args, map[string]bool{"-r": true, "--require": true, "--import": true, "--env-file": true, "--conditions": true, "-C": true, "--cwd": true, "--config": true}, 'p', "--print")
	case "perl":
		return hasRedirectedScript || hasShortOrLongFlagBeforeOperand(args, map[string]bool{"-I": true, "-M": true, "-m": true, "-x": true}, 'e', "") ||
			hasShortOrLongFlagBeforeOperand(args, map[string]bool{"-I": true, "-M": true, "-m": true, "-x": true}, 'E', "")
	case "ruby", "osascript", "lua", "luajit":
		return hasRedirectedScript || hasShortOrLongFlagBeforeOperand(args, map[string]bool{"-I": true, "-r": true, "-C": true, "-l": true}, 'e', "")
	case "php":
		return hasRedirectedScript || hasShortOrLongFlagBeforeOperand(args, map[string]bool{"-d": true, "-c": true, "-f": true}, 'r', "")
	case "deno":
		if hasRedirectedScript {
			return true
		}
		subs, unknown := parseCLISubcommands(args, genericPkgFlagSpec, 1)
		return (len(subs) > 0 && subs[0] == "eval") || (unknown && containsAnyTokenFold(args, "eval"))
	case "pwsh", "powershell":
		if hasRedirectedScript {
			return true
		}
		for _, a := range args {
			if a == "--" {
				break
			}
			if !strings.HasPrefix(a, "-") {
				break
			}
			low := strings.ToLower(a)
			switch low {
			case "-c", "-command", "-e", "-ec", "-enc", "-encodedcommand":
				return true
			}
			if strings.HasPrefix(low, "-command:") || strings.HasPrefix(low, "-encodedcommand:") {
				return true
			}
		}
	}
	return false
}

func hasPythonDashC(args []string) bool {
	for i := 0; i < len(args); i++ {
		a := args[i]
		if a == "--" || a == "-" || !strings.HasPrefix(a, "-") {
			return false
		}
		if a == "-W" || a == "-X" || a == "--check-hash-based-pycs" {
			i++
			continue
		}
		if strings.HasPrefix(a, "--") {
			continue
		}
		for k := 1; k < len(a); k++ {
			switch a[k] {
			case 'c':
				return true
			case 'm':
				// -m terminates Python option parsing; trailing args belong to the module.
				return false
			case 'W', 'X':
				if k == len(a)-1 {
					i++
				}
				k = len(a) // rest of token is attached value
			}
		}
	}
	return false
}

func hasShortOrLongFlagBeforeOperand(args []string, valueFlags map[string]bool, short byte, long string) bool {
	for i := 0; i < len(args); i++ {
		a := args[i]
		if a == "--" || a == "-" || !strings.HasPrefix(a, "-") {
			return false
		}
		if long != "" && (a == long || strings.HasPrefix(a, long+"=")) {
			return true
		}
		if strings.HasPrefix(a, "--") {
			if !strings.ContainsRune(a, '=') && valueFlags[a] {
				i++
			}
			continue
		}
		for k := 1; k < len(a); k++ {
			if short != 0 && a[k] == short {
				return true
			}
			sf := "-" + string(a[k])
			if valueFlags[sf] {
				if k == len(a)-1 {
					i++
				}
				break
			}
		}
	}
	return false
}

func isMutatingShellCmd(cmd string) bool {
	switch strings.ToLower(filepath.Base(cmd)) {
	case "rm", "rmdir", "unlink", "shred", "srm", "mv", "cp", "tee", "touch", "truncate", "chmod", "chown", "chgrp", "install", "ln", "dd", "sed", "patch":
		return true
	default:
		return false
	}
}

// isDangerousChmod detects setuid/setgid, sticky+world-writable, and world-writable
// octal modes (including arbitrary leading zeroes like 00777, 04755, 4700, 2755, 1777)
// as well as equivalent symbolic clauses (o+w, o+rwx, a+rwx, u=rwxs, +s, +w).
func isDangerousChmod(args []string) bool {
	for _, a := range args {
		if a == "--" {
			break
		}
		if strings.HasPrefix(a, "-") && len(a) > 1 {
			continue
		}
		if isOctalString(a) && len(a) >= 3 {
			v, err := strconv.ParseUint(a, 8, 32)
			if err != nil {
				continue
			}
			// Any setuid (04000), setgid (02000), or world-write (00002) bit is dangerous.
			if v&0o6000 != 0 || v&0o0002 != 0 {
				return true
			}
			continue
		}
		for _, clause := range strings.Split(strings.ToLower(a), ",") {
			if isDangerousSymbolicChmodClause(clause) {
				return true
			}
		}
	}
	return false
}

func isOctalString(s string) bool {
	if s == "" {
		return false
	}
	for i := 0; i < len(s); i++ {
		if s[i] < '0' || s[i] > '7' {
			return false
		}
	}
	return true
}

func isDangerousSymbolicChmodClause(clause string) bool {
	if clause == "" {
		return false
	}
	opIdx := strings.IndexAny(clause, "+-=")
	if opIdx < 0 {
		return false
	}
	who := clause[:opIdx]
	for i := 0; i < len(who); i++ {
		if who[i] != 'u' && who[i] != 'g' && who[i] != 'o' && who[i] != 'a' {
			return false
		}
	}
	affectsOther := who == "" || strings.ContainsAny(who, "oa")
	rest := clause[opIdx:]
	for len(rest) > 0 {
		op := rest[0]
		rest = rest[1:]
		nextOp := strings.IndexAny(rest, "+-=")
		perms := rest
		if nextOp >= 0 {
			perms = rest[:nextOp]
			rest = rest[nextOp:]
		} else {
			rest = ""
		}
		if op == '+' || op == '=' {
			if strings.ContainsRune(perms, 's') {
				return true
			}
			if affectsOther && strings.ContainsRune(perms, 'w') {
				return true
			}
		}
	}
	return false
}

func hasSedInPlace(args []string) bool {
	for _, a := range args {
		if a == "--" {
			return false
		}
		if a == "-i" || a == "--in-place" || strings.HasPrefix(a, "-i") || strings.HasPrefix(a, "--in-place=") {
			return true
		}
	}
	return false
}

// extractSedWriteTargets extracts destination paths written via sed 'w file'
// or 's/.../.../w file' commands.
func extractSedWriteTargets(args []string) []string {
	var scripts []string
	hasExplicitScript := false
	endOfFlags := false
	for i := 0; i < len(args); i++ {
		a := args[i]
		if !endOfFlags && a == "--" {
			endOfFlags = true
			continue
		}
		if !endOfFlags && (a == "-e" || a == "--expression") {
			hasExplicitScript = true
			if i+1 < len(args) {
				scripts = append(scripts, args[i+1])
				i++
			}
			continue
		}
		if !endOfFlags && strings.HasPrefix(a, "--expression=") {
			hasExplicitScript = true
			scripts = append(scripts, strings.TrimPrefix(a, "--expression="))
			continue
		}
		if !endOfFlags && (a == "-f" || a == "--file") {
			hasExplicitScript = true
			i++
			continue
		}
		if !endOfFlags && strings.HasPrefix(a, "-") {
			continue
		}
		if !hasExplicitScript {
			scripts = append(scripts, a)
			hasExplicitScript = true
		}
	}

	var targets []string
	for _, sc := range scripts {
		for _, stmt := range strings.Split(sc, ";") {
			s := strings.TrimSpace(stmt)
			// Strip leading address prefix (digits, $, commas, spaces, /regex/).
			s = stripSedAddressPrefix(s)
			if len(s) >= 2 && (s[0] == 'w' || s[0] == 'W') && (s[1] == ' ' || s[1] == '\t') {
				if t := strings.TrimSpace(s[2:]); t != "" {
					targets = append(targets, t)
				}
				continue
			}
			// Match substitution flag: s<delim>...<delim>...<delim>[flags]w <file>.
			if len(s) >= 4 && s[0] == 's' {
				if t := extractSedSubstWriteTarget(s); t != "" {
					targets = append(targets, t)
				}
			}
		}
	}
	return targets
}

func stripSedAddressPrefix(s string) string {
	i := 0
	for i < len(s) {
		c := s[i]
		if (c >= '0' && c <= '9') || c == '$' || c == ',' || c == '!' || c == ' ' || c == '\t' {
			i++
			continue
		}
		if c == '/' {
			i++
			for i < len(s) {
				if s[i] == '\\' && i+1 < len(s) {
					i += 2
					continue
				}
				if s[i] == '/' {
					i++
					break
				}
				i++
			}
			continue
		}
		break
	}
	return s[i:]
}

func extractSedSubstWriteTarget(s string) string {
	delim := s[1]
	seen := 0
	for i := 2; i < len(s); i++ {
		if s[i] == '\\' && i+1 < len(s) {
			i++
			continue
		}
		if s[i] == delim {
			seen++
			if seen == 2 {
				flags := s[i+1:]
				if idx := strings.IndexByte(flags, 'w'); idx >= 0 {
					return strings.TrimSpace(flags[idx+1:])
				}
				return ""
			}
		}
	}
	return ""
}

func extractSedInputFiles(args []string) []string {
	var files []string
	hasExplicitScript := false
	endOfFlags := false
	for i := 0; i < len(args); i++ {
		a := args[i]
		if !endOfFlags && a == "--" {
			endOfFlags = true
			continue
		}
		if !endOfFlags && (a == "-e" || a == "--expression" || a == "-f" || a == "--file") {
			hasExplicitScript = true
			i++
			continue
		}
		if !endOfFlags && (strings.HasPrefix(a, "--expression=") || strings.HasPrefix(a, "--file=")) {
			hasExplicitScript = true
			continue
		}
		if !endOfFlags && strings.HasPrefix(a, "-") {
			continue
		}
		if !hasExplicitScript {
			// Skip inline script; also note BSD `sed -i '' 's/a/b/' file`.
			if a == "" {
				continue
			}
			hasExplicitScript = true
			continue
		}
		files = append(files, a)
	}
	return files
}

func extractCopyMoveDestinations(args []string) []string {
	var dests []string
	var pos []string
	endOfFlags := false
	for i := 0; i < len(args); i++ {
		a := args[i]
		if !endOfFlags && a == "--" {
			endOfFlags = true
			continue
		}
		if !endOfFlags && (a == "-t" || a == "--target-directory") {
			if i+1 < len(args) {
				dests = append(dests, args[i+1])
				i++
			}
			continue
		}
		if !endOfFlags && strings.HasPrefix(a, "--target-directory=") {
			dests = append(dests, strings.TrimPrefix(a, "--target-directory="))
			continue
		}
		if !endOfFlags && strings.HasPrefix(a, "-t") && len(a) > 2 {
			dests = append(dests, a[2:])
			continue
		}
		if !endOfFlags && (a == "-S" || a == "--suffix" || a == "-m" || a == "--mode" || a == "-o" || a == "--owner" || a == "-g" || a == "--group") {
			i++
			continue
		}
		if !endOfFlags && strings.HasPrefix(a, "-") && len(a) > 1 {
			continue
		}
		pos = append(pos, a)
	}
	if len(dests) == 0 && len(pos) > 0 {
		dests = append(dests, pos[len(pos)-1])
	}
	return dests
}

// hasUnsafePkgManagerTierAFlag refuses Tier A auto-approval when config, rc,
// shell, preload, registry, or outside-workspace directory flags are passed.
func hasUnsafePkgManagerTierAFlag(cmd string, args []string, workspaceRoot string) bool {
	switch cmd {
	case "npm":
		return hasShortOrLongFlag(args, 0, "--script-shell") ||
			hasShortOrLongFlag(args, 0, "--userconfig") ||
			hasShortOrLongFlag(args, 0, "--globalconfig") ||
			hasShortOrLongFlag(args, 0, "--registry") ||
			hasShortOrLongFlag(args, 0, "--cache") ||
			hasOutsideWorkspaceFlagValue(args, workspaceRoot, 'C', "--prefix")
	case "pnpm":
		return hasShortOrLongFlag(args, 0, "--config") ||
			hasShortOrLongFlag(args, 0, "--script-shell") ||
			hasShortOrLongFlag(args, 0, "--registry") ||
			hasShortOrLongFlag(args, 0, "--store-dir") ||
			hasShortOrLongFlag(args, 0, "--virtual-store-dir") ||
			hasOutsideWorkspaceFlagValue(args, workspaceRoot, 'C', "--dir")
	case "yarn":
		return hasShortOrLongFlag(args, 0, "--use-yarnrc") ||
			hasShortOrLongFlag(args, 0, "--registry") ||
			hasShortOrLongFlag(args, 0, "--cache-folder") ||
			hasShortOrLongFlag(args, 0, "--modules-folder") ||
			hasOutsideWorkspaceFlagValue(args, workspaceRoot, 0, "--cwd")
	case "bun":
		return hasShortOrLongFlag(args, 'r', "--preload") ||
			hasShortOrLongFlag(args, 'c', "--config") ||
			hasShortOrLongFlag(args, 0, "--env-file") ||
			hasOutsideWorkspaceFlagValue(args, workspaceRoot, 0, "--cwd")
	}
	return false
}

func hasOutsideWorkspaceFlagValue(args []string, workspaceRoot string, short byte, long string) bool {
	if workspaceRoot == "" {
		return false
	}
	for _, v := range extractFlagValues(args, short, long) {
		if isOutsideWorkspace(v, workspaceRoot) {
			return true
		}
	}
	return false
}

// extractDashCArg parses POSIX/bash/zsh/fish shell option clusters accurately so
// invocations such as `bash -c -- "cmd"`, `bash -c -l "cmd"`, `sh -c -e "cmd"`,
// `sh -o errexit -c "cmd"`, `bash -O extglob -c "cmd"`, `fish --command "cmd"`,
// and `fish -C "cmd"` return the actual inline command string.
func extractDashCArg(shellName string, args []string) (string, bool) {
	isFish := shellName == "fish"
	sawC := false
	sawUnknownOpt := false
	for i := 0; i < len(args); i++ {
		a := args[i]
		if a == "--" {
			if sawC && i+1 < len(args) {
				return args[i+1], true
			}
			return "", sawC
		}
		if strings.HasPrefix(a, "--") {
			if isFish {
				if a == "--command" || a == "--init-command" {
					if i+1 < len(args) {
						return args[i+1], true
					}
					return "", true
				}
				if strings.HasPrefix(a, "--command=") {
					return strings.TrimPrefix(a, "--command="), true
				}
				if strings.HasPrefix(a, "--init-command=") {
					return strings.TrimPrefix(a, "--init-command="), true
				}
			}
			switch a {
			case "--rcfile", "--init-file", "--o", "--profile", "--profile-startup", "--debug", "--debug-output", "--features":
				i++
			case "--login", "--norc", "--noprofile", "--posix", "--restricted", "--verbose", "--noediting", "--interactive", "--private", "--no-execute", "--no-config", "--print-rusage-self", "--print-rusage-children":
				// known boolean long flags
			default:
				if !strings.ContainsRune(a, '=') {
					sawUnknownOpt = true
				}
			}
			continue
		}
		if (strings.HasPrefix(a, "-") || strings.HasPrefix(a, "+")) && len(a) > 1 {
			if a == "-o" || a == "+o" || a == "-O" || a == "+O" {
				i++
				continue
			}
			if isFish && a[0] == '-' && (a == "-C" || strings.HasPrefix(a, "-C")) {
				if len(a) > 2 {
					return a[2:], true
				}
				if i+1 < len(args) {
					return args[i+1], true
				}
				return "", true
			}
			if a[0] == '-' && strings.ContainsRune(a[1:], 'c') {
				sawC = true
			}
			if last := a[len(a)-1]; last == 'o' || last == 'O' {
				i++
				continue
			}
			for k := 1; k < len(a); k++ {
				if !strings.ContainsRune("abCefhijklmnpqrstuvxBcdeEHPToOs", rune(a[k])) {
					sawUnknownOpt = true
				}
			}
			continue
		}
		// First non-option operand.
		if sawC {
			return a, true
		}
		// Fail closed if an earlier unrecognized flag may have consumed this operand
		// and an inline command flag appears later before '--'.
		if sawUnknownOpt {
			for j := i + 1; j < len(args); j++ {
				tok := args[j]
				if tok == "--" {
					break
				}
				if (strings.HasPrefix(tok, "-") && !strings.HasPrefix(tok, "--") && strings.ContainsRune(tok[1:], 'c')) ||
					(isFish && (tok == "-C" || tok == "--command" || strings.HasPrefix(tok, "--command=") || tok == "--init-command" || strings.HasPrefix(tok, "--init-command="))) {
					if j+1 < len(args) {
						return args[j+1], true
					}
					return "", true
				}
			}
		}
		return "", false
	}
	return "", sawC
}

func positionalArgs(args []string) []string {
	var out []string
	endOfFlags := false
	for _, a := range args {
		if !endOfFlags && a == "--" {
			endOfFlags = true
			continue
		}
		if !endOfFlags && strings.HasPrefix(a, "-") && len(a) > 1 {
			continue
		}
		out = append(out, a)
	}
	return out
}

// hasShortOrLongFlag detects exact long flags (--flag / --flag=val) and short
// flags including combined/attached forms (-o, -ofile, -uo, -uofile).
func hasShortOrLongFlag(args []string, short byte, long string) bool {
	for _, a := range args {
		if a == "--" {
			return false
		}
		if long != "" && (a == long || strings.HasPrefix(a, long+"=")) {
			return true
		}
		if short != 0 && strings.HasPrefix(a, "-") && !strings.HasPrefix(a, "--") && len(a) > 1 {
			if strings.IndexByte(a[1:], short) >= 0 {
				return true
			}
		}
	}
	return false
}

func extractFlagValues(args []string, short byte, long string) []string {
	var out []string
	for i := 0; i < len(args); i++ {
		a := args[i]
		if a == "--" {
			break
		}
		if long != "" {
			if a == long && i+1 < len(args) {
				out = append(out, args[i+1])
				i++
				continue
			}
			if strings.HasPrefix(a, long+"=") {
				out = append(out, strings.TrimPrefix(a, long+"="))
				continue
			}
		}
		if short != 0 && strings.HasPrefix(a, "-") && !strings.HasPrefix(a, "--") && len(a) > 1 {
			if idx := strings.IndexByte(a[1:], short); idx >= 0 {
				rest := a[1+idx+1:]
				if rest != "" {
					out = append(out, rest)
				} else if i+1 < len(args) {
					out = append(out, args[i+1])
					i++
				}
			}
		}
	}
	return out
}

func hasAnySingleDashFlag(args []string, flags ...string) bool {
	for _, a := range args {
		if a == "--" {
			return false
		}
		for _, f := range flags {
			if a == f || strings.HasPrefix(a, f+"=") || a == "-"+f || strings.HasPrefix(a, "-"+f+"=") {
				return true
			}
		}
	}
	return false
}

func extractLongSingleDashValues(args []string, flag string) []string {
	var out []string
	dbl := "-" + flag
	for i := 0; i < len(args); i++ {
		a := args[i]
		if a == "--" {
			break
		}
		if (a == flag || a == dbl) && i+1 < len(args) {
			out = append(out, args[i+1])
			i++
			continue
		}
		if strings.HasPrefix(a, flag+"=") {
			out = append(out, strings.TrimPrefix(a, flag+"="))
			continue
		}
		if strings.HasPrefix(a, dbl+"=") {
			out = append(out, strings.TrimPrefix(a, dbl+"="))
			continue
		}
	}
	return out
}

func isAllDigits(s string) bool {
	if s == "" {
		return false
	}
	for i := 0; i < len(s); i++ {
		if s[i] < '0' || s[i] > '9' {
			return false
		}
	}
	return true
}

func anySecretArg(args []string) bool {
	for _, a := range args {
		if isSecretPath(a) {
			return true
		}
	}
	return false
}

// isSecretPath detects well-known credential, SSH, TLS key, .env, and keychain
// paths across absolute, tilde, relative, and repeated-slash spellings.
func isSecretPath(raw string) bool {
	p := strings.TrimSpace(raw)
	if p == "" {
		return false
	}
	norm := strings.ToLower(strings.ReplaceAll(p, "\\", "/"))
	norm = path.Clean(norm)
	if norm == "" || norm == "." || norm == "/" {
		return false
	}

	parts := strings.Split(norm, "/")
	for i, seg := range parts {
		if seg == "" || seg == "." || seg == ".." || strings.HasPrefix(seg, "~") {
			continue
		}
		if seg == ".ssh" || seg == ".gnupg" || seg == "keychains" {
			return true
		}
		if i+1 < len(parts) {
			next := parts[i+1]
			if (seg == ".aws" && next == "credentials") || (seg == ".kube" && next == "config") {
				return true
			}
		}
	}

	base := parts[len(parts)-1]
	if base == "keychain" || strings.HasSuffix(base, ".keychain") || strings.HasSuffix(base, ".keychain-db") {
		return true
	}
	if base == ".env" || strings.HasPrefix(base, ".env.") {
		switch base {
		case ".env.example", ".env.sample", ".env.template", ".env.dist":
			return false
		default:
			return true
		}
	}
	switch base {
	case "id_rsa", "id_ed25519", "id_ecdsa", "id_dsa", "authorized_keys", ".netrc", ".npmrc", ".pypirc":
		return true
	}
	for _, ext := range []string{".pem", ".key", ".p12", ".pfx", ".jks", ".keystore", ".kdbx"} {
		if strings.HasSuffix(base, ext) {
			return true
		}
	}
	return false
}

func isRootOrHomePath(raw string) bool {
	p := strings.TrimSpace(raw)
	switch p {
	case "/", "/*", "~", "~/", "~/*", "$HOME", "${HOME}", "$HOME/", "${HOME}/", ".", "..", "../":
		return true
	}
	clean := filepath.Clean(p)
	return clean == "/" || clean == ".."
}

func isOutsideWorkspace(targetPath, workspaceRoot string) bool {
	target := strings.TrimSpace(targetPath)
	root := strings.TrimSpace(workspaceRoot)
	if target == "" || root == "" {
		return false
	}
	// Any unexpanded environment variable path prefix ($VAR, ${VAR}) fails closed.
	if strings.HasPrefix(target, "$") {
		return true
	}
	// Handle tilde paths (~, ~/..., ~otheruser/...).
	if strings.HasPrefix(target, "~") {
		if (target == "~" || strings.HasPrefix(target, "~/")) &&
			(root == "~" || strings.HasPrefix(root, "~/")) {
			const synthHome = "/__airtty_home__"
			cleanRoot := path.Clean(synthHome + strings.TrimPrefix(strings.ReplaceAll(root, "\\", "/"), "~"))
			cleanTarget := path.Clean(synthHome + strings.TrimPrefix(strings.ReplaceAll(target, "\\", "/"), "~"))
			return !pathWithinRoot(cleanTarget, cleanRoot)
		}
		// ~otheruser/... or mismatched home vs absolute workspaceRoot -> fail closed.
		return true
	}
	if strings.HasPrefix(root, "~") {
		// Absolute target against tilde root cannot be proven inside root without host lookup.
		if filepath.IsAbs(target) {
			return true
		}
		const synthHome = "/__airtty_home__"
		cleanRoot := path.Clean(synthHome + strings.TrimPrefix(strings.ReplaceAll(root, "\\", "/"), "~"))
		cleanTarget := path.Clean(cleanRoot + "/" + strings.ReplaceAll(target, "\\", "/"))
		return !pathWithinRoot(cleanTarget, cleanRoot)
	}

	cleanRoot := filepath.Clean(root)
	var cleanTarget string
	if filepath.IsAbs(target) {
		cleanTarget = filepath.Clean(target)
	} else {
		cleanTarget = filepath.Clean(filepath.Join(cleanRoot, target))
	}
	rel, err := filepath.Rel(cleanRoot, cleanTarget)
	if err != nil {
		return true
	}
	return rel == ".." || strings.HasPrefix(rel, ".."+string(filepath.Separator))
}

func pathWithinRoot(cleanTarget, cleanRoot string) bool {
	if cleanTarget == cleanRoot {
		return true
	}
	if cleanRoot == "/" {
		return strings.HasPrefix(cleanTarget, "/")
	}
	return strings.HasPrefix(cleanTarget, cleanRoot+"/")
}

// matchPolicyPattern matches workspace patterns such as "read:*", "search:*",
// "shell:go test *", "git:push*", "edit:Makefile", "edit:secrets/**", "tool:Edit".
func matchPolicyPattern(pattern string, cat toolCategory, tool, cmd, target, workspaceRoot string) bool {
	p := strings.TrimSpace(pattern)
	if p == "" {
		return false
	}
	matchTarget := func(body string) bool {
		if body == "*" || body == "**" {
			return true
		}
		if target == "" {
			return false
		}
		if wildcardMatch(body, target) {
			return true
		}
		if workspaceRoot != "" {
			cleanRoot := filepath.Clean(workspaceRoot)
			cleanTarget := filepath.Clean(target)
			if rel, err := filepath.Rel(cleanRoot, cleanTarget); err == nil && rel != ".." && !strings.HasPrefix(rel, ".."+string(filepath.Separator)) {
				if wildcardMatch(body, filepath.ToSlash(rel)) {
					return true
				}
			}
		}
		return false
	}

	if idx := strings.IndexByte(p, ':'); idx > 0 {
		prefix := strings.ToLower(strings.TrimSpace(p[:idx]))
		body := strings.TrimSpace(p[idx+1:])
		switch prefix {
		case "read":
			return cat == catRead && (matchTarget(body) || wildcardMatchFold(body, tool))
		case "search":
			return cat == catSearch && (matchTarget(body) || wildcardMatchFold(body, tool))
		case "edit":
			return cat == catEdit && matchTarget(body)
		case "shell":
			return cat == catShell && wildcardMatch(body, cmd)
		case "git":
			if cat != catShell {
				return false
			}
			parsed, err := parseShellCommand(cmd)
			if err != nil || len(parsed.segments) != 1 {
				return false
			}
			u := unwrapSegment(parsed.segments[0].tokens)
			if !strings.EqualFold(filepath.Base(u.cmd), "git") {
				return false
			}
			sub, rest, _ := parseGitSubcommand(u.args)
			full := strings.TrimSpace(sub + " " + strings.Join(rest, " "))
			return wildcardMatch(body, full) || wildcardMatch(body, sub)
		case "tool":
			return wildcardMatchFold(body, tool)
		default:
			return false
		}
	}
	return wildcardMatchFold(p, tool) || (cmd != "" && wildcardMatch(p, cmd))
}

func wildcardMatchFold(pattern, text string) bool {
	return wildcardMatch(strings.ToLower(pattern), strings.ToLower(text))
}

// wildcardMatch performs linear-time glob matching supporting '*' (matching any
// rune sequence including '/') and '?' (matching any single rune).
func wildcardMatch(pattern, text string) bool {
	pr := []rune(pattern)
	tr := []rune(text)
	pi, ti := 0, 0
	starIdx := -1
	matchIdx := 0
	for ti < len(tr) {
		if pi < len(pr) && (pr[pi] == '?' || pr[pi] == tr[ti]) {
			pi++
			ti++
		} else if pi < len(pr) && pr[pi] == '*' {
			starIdx = pi
			matchIdx = ti
			pi++
		} else if starIdx != -1 {
			pi = starIdx + 1
			matchIdx++
			ti = matchIdx
		} else {
			return false
		}
	}
	for pi < len(pr) && pr[pi] == '*' {
		pi++
	}
	return pi == len(pr)
}
