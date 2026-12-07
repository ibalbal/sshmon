package agent

import (
	"fmt"
	"path/filepath"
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

// WorkspacePolicyRules represents optional per-workspace policy overlays
// (e.g. parsed from airtty.yaml autoApproval). Hardcoded Tier C blocks can
// NEVER be weakened or bypassed by these rules.
type WorkspacePolicyRules struct {
	Preset         string   `json:"preset,omitempty"` // balanced (default) | strict
	Allow          []string `json:"allow,omitempty"`
	Ask            []string `json:"ask,omitempty"`
	AlwaysEscalate []string `json:"alwaysEscalate,omitempty"`
}

// WorkspaceGrant is an in-memory per-workspace "always allow" grant recorded
// when a user approves a Tier B action with scope=workspace. Grants never
// override hardcoded Tier C rules or AlwaysEscalate rules.
type WorkspaceGrant struct {
	GrantID        string `json:"grantId"`
	WorkspaceID    string `json:"workspaceId"`
	ToolPattern    string `json:"toolPattern"`
	CommandPattern string `json:"commandPattern,omitempty"`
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
// for a tool and optional command wildcard pattern. Duplicate grants are merged.
// Hardcoded Tier C checks still block matching high-risk commands.
func (e *PolicyEngine) GrantWorkspaceAllow(workspaceID, toolPattern, commandPattern string) WorkspaceGrant {
	ws := strings.TrimSpace(workspaceID)
	tp := strings.TrimSpace(toolPattern)
	cp := strings.TrimSpace(commandPattern)
	if ws == "" || (tp == "" && cp == "") {
		return WorkspaceGrant{}
	}
	if tp == "" {
		tp = "*"
	}

	e.mu.Lock()
	defer e.mu.Unlock()
	for _, existing := range e.grants[ws] {
		if strings.EqualFold(existing.ToolPattern, tp) && existing.CommandPattern == cp {
			return existing
		}
	}
	e.nextSeq++
	g := WorkspaceGrant{
		GrantID:        fmt.Sprintf("ws.grant.%d", e.nextSeq),
		WorkspaceID:    ws,
		ToolPattern:    tp,
		CommandPattern: cp,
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

// EvaluateForWorkspace classifies an action using:
//  1. Hardcoded Tier C rules (NEVER overridable)
//  2. Workspace AlwaysEscalate overlay (can only escalate to Tier C)
//  3. Workspace Ask overlay (can downgrade Tier A -> Tier B)
//  4. Default Tier A / Tier B classification
//  5. Workspace Allow rules & in-memory workspace grants (only for Tier B)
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
			if matchPolicyPattern(pat, category, tool, cmd, target) {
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

	// Step 3: Base classification (Tier A or Tier B).
	strict := workspaceRules != nil && strings.EqualFold(strings.TrimSpace(workspaceRules.Preset), "strict")
	base := classifyDefaultTier(category, tool, cmd, target, root, strict)

	// Step 4: Workspace Ask overlay (forces Tier A down to Tier B).
	if workspaceRules != nil && base.AllowAuto {
		for i, pat := range workspaceRules.Ask {
			if matchPolicyPattern(pat, category, tool, cmd, target) {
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

	if base.AllowAuto {
		return base
	}

	// Step 5: Workspace Allow overlay and runtime grants (only promote Tier B; never Tier C).
	if base.Tier == proto.PolicyTierBAsk {
		if workspaceRules != nil {
			for i, pat := range workspaceRules.Allow {
				if matchPolicyPattern(pat, category, tool, cmd, target) {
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
	}

	return base
}

func (e *PolicyEngine) matchWorkspaceGrant(workspaceID, tool, cmd string) (WorkspaceGrant, bool) {
	e.mu.RLock()
	defer e.mu.RUnlock()
	for _, g := range e.grants[strings.TrimSpace(workspaceID)] {
		if !wildcardMatchFold(g.ToolPattern, tool) {
			continue
		}
		if g.CommandPattern != "" && !wildcardMatch(g.CommandPattern, cmd) {
			continue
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
	// File-modifying tools targeting sensitive secret/key paths or escaping workspace.
	if cat == catEdit && targetPath != "" {
		if isSecretPath(targetPath) {
			return tierC(proto.RiskCritical, "builtin.tier_c.secret_path_write", fmt.Sprintf("write to sensitive secret/key path %q requires explicit approval", targetPath))
		}
		if workspaceRoot != "" && isOutsideWorkspace(targetPath, workspaceRoot) {
			return tierC(proto.RiskHigh, "builtin.tier_c.write_outside_workspace", fmt.Sprintf("write outside workspace root %q requires explicit approval", workspaceRoot))
		}
	}

	if cat != catShell && cmd == "" {
		return PolicyVerdict{}, false
	}
	if cmd == "" {
		return PolicyVerdict{}, false
	}

	// Non-shell tool carrying target path checks already ran; inspect shell syntax.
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
	if len(parsed.segments) == 0 {
		return PolicyVerdict{}, false
	}

	// Detect remote download piped into a shell/interpreter (e.g. curl|sh, wget|bash).
	for i := 0; i < len(parsed.operators); i++ {
		op := parsed.operators[i]
		if (op == "|" || op == "|&") && i+1 < len(parsed.segments) {
			left := unwrapSegment(parsed.segments[i].tokens)
			right := unwrapSegment(parsed.segments[i+1].tokens)
			if isDownloaderCmd(left.cmd) && isShellOrInterpreter(right.cmd) {
				return tierC(proto.RiskCritical, "builtin.tier_c.pipe_to_shell", fmt.Sprintf("piping %s output into %s requires explicit approval", left.cmd, right.cmd))
			}
		}
	}

	// Inspect every sub-command segment for hardcoded Tier C hazards.
	for _, seg := range parsed.segments {
		if v, blocked := checkSegmentRedirectionsTierC(seg.redirectTargets, workspaceRoot); blocked {
			return v, true
		}
		if v, blocked := checkSegmentTierC(seg, targetPath, workspaceRoot, depth); blocked {
			return v, true
		}
	}

	// Chaining rule (hardcoded Tier C): any ; / && / || / | / & where ANY
	// sub-command is non-Tier-A (or carries output redirection) escalates to Tier C.
	if len(parsed.operators) > 0 {
		for _, seg := range parsed.segments {
			if len(seg.redirectTargets) > 0 || !isSegmentDefaultTierA(seg, workspaceRoot, false) {
				return tierC(proto.RiskHigh, "builtin.tier_c.shell_chaining", "chained shell command contains a non-Tier-A sub-command or redirection")
			}
		}
	}

	return PolicyVerdict{}, false
}

func checkSegmentRedirectionsTierC(targets []string, workspaceRoot string) (PolicyVerdict, bool) {
	for _, t := range targets {
		clean := strings.TrimSpace(t)
		if clean == "" || clean == "/dev/null" {
			continue
		}
		if isSecretPath(clean) {
			return tierC(proto.RiskCritical, "builtin.tier_c.secret_path_write", fmt.Sprintf("shell redirection writes to sensitive path %q", clean))
		}
		if workspaceRoot != "" && isOutsideWorkspace(clean, workspaceRoot) {
			return tierC(proto.RiskHigh, "builtin.tier_c.write_outside_workspace", fmt.Sprintf("shell redirection writes outside workspace to %q", clean))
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
	if u.sawPrivilege {
		return tierC(proto.RiskCritical, "builtin.tier_c.privilege_escalation", "privilege escalation command requires explicit approval")
	}
	if u.sawEnvSplit {
		return tierC(proto.RiskCritical, "builtin.tier_c.shell_injection", "env -S/--split-string bypasses direct argument parsing and requires explicit approval")
	}
	cmd := strings.ToLower(filepath.Base(u.cmd))
	args := u.args

	// Privilege escalation.
	switch cmd {
	case "sudo", "su", "doas", "pkexec", "runuser":
		return tierC(proto.RiskCritical, "builtin.tier_c.privilege_escalation", fmt.Sprintf("privilege escalation via %s requires explicit approval", cmd))
	case "eval":
		return tierC(proto.RiskCritical, "builtin.tier_c.shell_eval", "shell eval requires explicit approval")
	}

	// Nested shell invocation via -c: inspect inner payload recursively.
	if isPosixShell(cmd) {
		if script, ok := extractDashCArg(args); ok {
			if v, blocked := checkShellTierC(script, targetPath, workspaceRoot, depth+1); blocked {
				return v, true
			}
		}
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
	case "go":
		if len(args) > 0 && args[0] == "test" {
			for _, a := range args[1:] {
				if a == "-exec" || strings.HasPrefix(a, "-exec=") {
					return tierC(proto.RiskHigh, "builtin.tier_c.shell_injection", "go test -exec runs an arbitrary wrapper binary")
				}
			}
		}
	case "git":
		if v, blocked := checkGitTierC(args); blocked {
			return v, true
		}
	case "npm", "pnpm", "yarn", "bun":
		sub := firstSubcommand(args)
		if sub == "publish" || sub == "unpublish" {
			return tierC(proto.RiskCritical, "builtin.tier_c.publish_or_deploy", fmt.Sprintf("%s %s requires explicit approval", cmd, sub))
		}
	case "cargo":
		sub := firstSubcommand(args)
		if sub == "publish" || sub == "yank" {
			return tierC(proto.RiskCritical, "builtin.tier_c.publish_or_deploy", fmt.Sprintf("cargo %s requires explicit approval", sub))
		}
	case "twine":
		if firstSubcommand(args) == "upload" {
			return tierC(proto.RiskCritical, "builtin.tier_c.publish_or_deploy", "twine upload requires explicit approval")
		}
	case "poetry", "uv", "flit":
		if firstSubcommand(args) == "publish" {
			return tierC(proto.RiskCritical, "builtin.tier_c.publish_or_deploy", fmt.Sprintf("%s publish requires explicit approval", cmd))
		}
	case "gem":
		if firstSubcommand(args) == "push" {
			return tierC(proto.RiskCritical, "builtin.tier_c.publish_or_deploy", "gem push requires explicit approval")
		}
	case "docker", "podman":
		sub := firstSubcommand(args)
		if sub == "push" {
			return tierC(proto.RiskCritical, "builtin.tier_c.publish_or_deploy", fmt.Sprintf("%s push requires explicit approval", cmd))
		}
	case "kubectl":
		sub := firstSubcommand(args)
		switch sub {
		case "apply", "delete", "replace", "patch", "drain", "cordon":
			return tierC(proto.RiskCritical, "builtin.tier_c.publish_or_deploy", fmt.Sprintf("kubectl %s requires explicit approval", sub))
		}
	case "helm":
		sub := firstSubcommand(args)
		switch sub {
		case "install", "upgrade", "uninstall", "delete", "rollback":
			return tierC(proto.RiskCritical, "builtin.tier_c.publish_or_deploy", fmt.Sprintf("helm %s requires explicit approval", sub))
		}
	case "terraform", "tofu":
		sub := firstSubcommand(args)
		if sub == "apply" || sub == "destroy" {
			return tierC(proto.RiskCritical, "builtin.tier_c.publish_or_deploy", fmt.Sprintf("%s %s requires explicit approval", cmd, sub))
		}
	case "pulumi":
		sub := firstSubcommand(args)
		if sub == "up" || sub == "destroy" {
			return tierC(proto.RiskCritical, "builtin.tier_c.publish_or_deploy", fmt.Sprintf("pulumi %s requires explicit approval", sub))
		}
	case "gh":
		subs := firstTwoSubcommands(args)
		if len(subs) >= 2 && subs[0] == "pr" && subs[1] == "merge" {
			return tierC(proto.RiskHigh, "builtin.tier_c.publish_or_deploy", "gh pr merge requires explicit approval")
		}
		if len(subs) >= 1 && subs[0] == "release" {
			return tierC(proto.RiskCritical, "builtin.tier_c.publish_or_deploy", "gh release requires explicit approval")
		}
	case "tee", "cp", "mv", "install", "touch", "truncate", "ln":
		pos := positionalArgs(args)
		if len(pos) > 0 {
			dests := pos
			if (cmd == "cp" || cmd == "mv" || cmd == "ln" || cmd == "install") && len(pos) >= 2 {
				dests = pos[len(pos)-1:]
			}
			for _, d := range dests {
				if isSecretPath(d) {
					return tierC(proto.RiskCritical, "builtin.tier_c.secret_path_write", fmt.Sprintf("%s targeting sensitive path %q requires explicit approval", cmd, d))
				}
			}
		}
	case "sed":
		if hasSedInPlace(args) && anySecretArg(args) {
			return tierC(proto.RiskCritical, "builtin.tier_c.secret_path_write", "in-place sed edit of sensitive path requires explicit approval")
		}
	case "security":
		sub := strings.ToLower(firstSubcommand(args))
		if strings.Contains(sub, "keychain") || strings.HasPrefix(sub, "add-") || strings.HasPrefix(sub, "delete-") || strings.HasPrefix(sub, "set-") || sub == "export" {
			return tierC(proto.RiskCritical, "builtin.tier_c.secret_path_write", fmt.Sprintf("keychain operation security %s requires explicit approval", sub))
		}
	}

	if targetPath != "" && isMutatingShellCmd(cmd) && isSecretPath(targetPath) {
		return tierC(proto.RiskCritical, "builtin.tier_c.secret_path_write", fmt.Sprintf("command writes sensitive path %q", targetPath))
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

func checkGitTierC(args []string) (PolicyVerdict, bool) {
	sub, rest, hasInlineConfig := parseGitSubcommand(args)
	if hasInlineConfig && (sub == "push") {
		return tierC(proto.RiskCritical, "builtin.tier_c.git_push", "git push requires explicit approval")
	}
	switch sub {
	case "push":
		risk := proto.RiskHigh
		for _, a := range rest {
			if a == "-f" || a == "--force" || strings.HasPrefix(a, "--force-with-lease") || strings.HasPrefix(a, "--force-if-includes") || a == "--mirror" || a == "--delete" || a == "-d" || strings.HasPrefix(a, "+") {
				risk = proto.RiskCritical
				break
			}
		}
		return tierC(risk, "builtin.tier_c.git_push", "git push requires explicit approval")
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
		// Any shell chaining (where all sub-commands are Tier A) or output redirection
		// stays Tier B rather than silent Tier A auto-approve.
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
		if len(seg.redirectTargets) > 0 {
			return PolicyVerdict{
				Tier:      proto.PolicyTierBAsk,
				RiskLevel: proto.RiskMedium,
				RuleID:    "builtin.tier_b.shell_redirect",
				AllowAuto: false,
				Reason:    "shell output redirection requires confirmation",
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

func matchSegmentTierARule(seg shellSegment, _ string, strict bool) (string, bool) {
	if len(seg.tokens) == 0 || len(seg.redirectTargets) > 0 {
		return "", false
	}
	u := unwrapSegment(seg.tokens)
	if u.sawXargs || u.sawPrivilege || u.cmd == "" {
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
		if anySecretArg(args) {
			return "", false
		}
		// sort -o writes a file.
		if cmd == "sort" && hasFlag(args, "-o", "--output") {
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
		case "status", "log", "show", "rev-parse", "describe", "ls-files", "blame", "shortlog":
			return "builtin.tier_a.git_readonly", true
		case "diff":
			for _, a := range rest {
				if a == "--output" || strings.HasPrefix(a, "--output=") || a == "--ext-diff" {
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
		sub := firstSubcommand(args)
		if sub == "test" {
			for _, a := range args {
				if a == "-exec" || strings.HasPrefix(a, "-exec=") {
					return "", false
				}
			}
			return "builtin.tier_a.unit_test", true
		}
		if sub == "vet" || sub == "version" || sub == "env" || sub == "list" {
			return "builtin.tier_a.lint_or_check", true
		}
		if sub == "fmt" {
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
		sub := firstSubcommand(args)
		if sub == "check" || sub == "format" {
			return "builtin.tier_a.lint_or_check", true
		}
	case "swift":
		if firstSubcommand(args) == "test" {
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
		switch firstSubcommand(args) {
		case "test":
			return "builtin.tier_a.unit_test", true
		case "check", "clippy":
			return "builtin.tier_a.lint_or_check", true
		case "fmt":
			return "builtin.tier_a.formatter", true
		}
	case "npm", "pnpm", "yarn", "bun":
		switch firstSubcommand(args) {
		case "test", "vitest", "jest":
			return "builtin.tier_a.unit_test", true
		case "lint", "typecheck":
			return "builtin.tier_a.lint_or_check", true
		}
	case "npx":
		switch firstSubcommand(args) {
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
		sub := firstSubcommand(u.args)
		if sub == "install" || sub == "i" || sub == "add" || sub == "ci" || sub == "update" || sub == "upgrade" {
			return PolicyVerdict{
				Tier:      proto.PolicyTierBAsk,
				RiskLevel: proto.RiskMedium,
				RuleID:    "builtin.tier_b.dep_install",
				AllowAuto: false,
				Reason:    fmt.Sprintf("dependency install (%s %s) requires scoped approval", cmd, sub),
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

// --- Shell tokenization & parsing (quote-aware, no external deps) ---

type shellSegment struct {
	tokens          []string
	redirectTargets []string
}

type parsedShell struct {
	segments    []shellSegment
	operators   []string
	hasCmdSubst bool
}

func parseShellCommand(src string) (parsedShell, error) {
	var out parsedShell
	var cur shellSegment
	var tok strings.Builder
	inTok := false
	inSingle := false
	inDouble := false
	expectRedirTarget := false

	flushToken := func() {
		if !inTok {
			return
		}
		word := tok.String()
		tok.Reset()
		inTok = false
		if expectRedirTarget {
			cur.redirectTargets = append(cur.redirectTargets, word)
			expectRedirTarget = false
			return
		}
		cur.tokens = append(cur.tokens, word)
	}
	flushSegment := func(op string) {
		flushToken()
		if len(cur.tokens) > 0 || len(cur.redirectTargets) > 0 {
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
			tok.WriteByte(c)
			inTok = true
			continue
		}

		// Unquoted state.
		if c == '\\' {
			if i+1 >= n {
				return parsedShell{}, fmt.Errorf("dangling escape at end of command")
			}
			i++
			tok.WriteByte(src[i])
			inTok = true
			continue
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
		if unicode.IsSpace(rune(c)) {
			flushToken()
			continue
		}
		if c == ';' {
			if expectRedirTarget {
				return parsedShell{}, fmt.Errorf("missing redirection target before ';'")
			}
			flushSegment(";")
			continue
		}
		if c == '&' {
			if i+1 < n && src[i+1] == '&' {
				if expectRedirTarget {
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
				expectRedirTarget = true
				continue
			}
			if expectRedirTarget {
				return parsedShell{}, fmt.Errorf("missing redirection target before '&'")
			}
			flushSegment("&")
			continue
		}
		if c == '|' {
			if expectRedirTarget {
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
			// Check for pure fd prefix token like "1" or "2" attached to ">".
			if inTok && isAllDigits(tok.String()) {
				tok.Reset()
				inTok = false
			} else {
				flushToken()
			}
			// Ignore pure fd duplication like 2>&1 (does not write a file).
			if i+1 < n && src[i+1] == '&' {
				j := i + 2
				for j < n && src[j] >= '0' && src[j] <= '9' {
					j++
				}
				if j > i+2 && (j == n || unicode.IsSpace(rune(src[j])) || src[j] == ';' || src[j] == '|' || src[j] == '&') {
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
			expectRedirTarget = true
			continue
		}
		if c == '<' && i+1 < n && src[i+1] == '>' {
			flushToken()
			i++
			expectRedirTarget = true
			continue
		}
		tok.WriteByte(c)
		inTok = true
	}

	if inSingle || inDouble {
		return parsedShell{}, fmt.Errorf("unterminated quote")
	}
	flushToken()
	if expectRedirTarget {
		return parsedShell{}, fmt.Errorf("missing redirection target")
	}
	if len(cur.tokens) > 0 || len(cur.redirectTargets) > 0 {
		out.segments = append(out.segments, cur)
	}
	return out, nil
}

type unwrappedCmd struct {
	envKeys      []string
	cmd          string
	args         []string
	sawPrivilege bool
	sawXargs     bool
	sawEnvSplit  bool
}

func unwrapSegment(tokens []string) unwrappedCmd {
	var res unwrappedCmd
	i := 0
	for i < len(tokens) {
		t := tokens[i]
		if key, ok := parseEnvAssignment(t); ok {
			res.envKeys = append(res.envKeys, key)
			i++
			continue
		}
		base := strings.ToLower(filepath.Base(t))
		switch base {
		case "command", "nohup", "time":
			i++
			for i < len(tokens) && strings.HasPrefix(tokens[i], "-") && tokens[i] != "--" {
				i++
			}
			if i < len(tokens) && tokens[i] == "--" {
				i++
			}
			continue
		case "env":
			i++
			for i < len(tokens) {
				if tokens[i] == "--" {
					i++
					break
				}
				if strings.HasPrefix(tokens[i], "-") {
					if tokens[i] == "-S" || strings.HasPrefix(tokens[i], "-S") || tokens[i] == "--split-string" || strings.HasPrefix(tokens[i], "--split-string=") {
						res.sawEnvSplit = true
						return res
					}
					if tokens[i] == "-u" && i+1 < len(tokens) {
						i += 2
						continue
					}
					i++
					continue
				}
				if key, ok := parseEnvAssignment(tokens[i]); ok {
					res.envKeys = append(res.envKeys, key)
					i++
					continue
				}
				break
			}
			continue
		case "nice":
			i++
			if i < len(tokens) && (tokens[i] == "-n" || strings.HasPrefix(tokens[i], "-")) {
				if tokens[i] == "-n" && i+1 < len(tokens) {
					i += 2
				} else {
					i++
				}
			}
			continue
		case "timeout":
			i++
			for i < len(tokens) && strings.HasPrefix(tokens[i], "-") {
				if (tokens[i] == "-k" || tokens[i] == "-s") && i+1 < len(tokens) {
					i += 2
					continue
				}
				i++
			}
			if i < len(tokens) {
				i++ // skip duration argument
			}
			continue
		case "xargs":
			res.sawXargs = true
			i++
			for i < len(tokens) && strings.HasPrefix(tokens[i], "-") {
				if (tokens[i] == "-I" || tokens[i] == "-n" || tokens[i] == "-P" || tokens[i] == "-L" || tokens[i] == "-d") && i+1 < len(tokens) {
					i += 2
					continue
				}
				i++
			}
			continue
		case "sudo", "doas", "pkexec":
			res.sawPrivilege = true
			res.cmd = t
			res.args = tokens[i+1:]
			return res
		}
		res.cmd = t
		res.args = tokens[i+1:]
		return res
	}
	return res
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
		if a == "-C" || a == "--git-dir" || a == "--work-tree" || a == "--namespace" || a == "--super-prefix" || a == "--exec-path" {
			if a == "--exec-path" {
				hasInlineConfig = true
			}
			i++
			continue
		}
		if strings.HasPrefix(a, "--exec-path=") || strings.HasPrefix(a, "--config-env=") {
			hasInlineConfig = true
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

func isPosixShell(cmd string) bool {
	switch strings.ToLower(filepath.Base(cmd)) {
	case "sh", "bash", "zsh", "dash", "ksh", "ash", "fish":
		return true
	default:
		return false
	}
}

func isShellOrInterpreter(cmd string) bool {
	b := strings.ToLower(filepath.Base(cmd))
	if isPosixShell(b) {
		return true
	}
	switch b {
	case "python", "python3", "perl", "ruby", "node", "deno", "bun", "php", "pwsh", "osascript", "sudo", "su", "doas":
		return true
	default:
		return false
	}
}

func isMutatingShellCmd(cmd string) bool {
	switch strings.ToLower(filepath.Base(cmd)) {
	case "rm", "mv", "cp", "tee", "touch", "truncate", "chmod", "chown", "chgrp", "install", "ln", "dd", "sed", "patch":
		return true
	default:
		return false
	}
}

func isDangerousChmod(args []string) bool {
	for _, a := range args {
		low := strings.ToLower(a)
		if low == "777" || low == "0777" || low == "a+rwx" || low == "ugo+rwx" || low == "a=rwx" || low == "ugo=rwx" ||
			strings.Contains(low, "+s") || low == "4777" || low == "2777" || low == "4755" || low == "6755" {
			return true
		}
	}
	return false
}

func hasSedInPlace(args []string) bool {
	for _, a := range args {
		if a == "-i" || a == "--in-place" || strings.HasPrefix(a, "-i") || strings.HasPrefix(a, "--in-place=") {
			return true
		}
	}
	return false
}

func extractDashCArg(args []string) (string, bool) {
	for i := 0; i < len(args); i++ {
		a := args[i]
		if a == "--" {
			return "", false
		}
		if a == "-c" || (strings.HasPrefix(a, "-") && !strings.HasPrefix(a, "--") && strings.ContainsRune(a[1:], 'c')) {
			if i+1 < len(args) {
				return args[i+1], true
			}
			return "", false
		}
	}
	return "", false
}

func firstSubcommand(args []string) string {
	for _, a := range args {
		if !strings.HasPrefix(a, "-") {
			return strings.ToLower(a)
		}
	}
	return ""
}

func firstTwoSubcommands(args []string) []string {
	var out []string
	for _, a := range args {
		if strings.HasPrefix(a, "-") {
			continue
		}
		out = append(out, strings.ToLower(a))
		if len(out) == 2 {
			break
		}
	}
	return out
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

func hasFlag(args []string, short, long string) bool {
	for _, a := range args {
		if a == "--" {
			return false
		}
		if a == short || a == long || (long != "" && strings.HasPrefix(a, long+"=")) {
			return true
		}
	}
	return false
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

// isSecretPath detects well-known credential, SSH, TLS key, .env, and keychain paths.
func isSecretPath(raw string) bool {
	p := strings.TrimSpace(raw)
	if p == "" {
		return false
	}
	// Normalize backslashes and double slashes for consistent segment matching.
	norm := strings.ToLower(strings.ReplaceAll(p, "\\", "/"))
	norm = strings.TrimRight(norm, "/")
	if norm == "" {
		return false
	}

	if norm == "~/.ssh" || strings.HasPrefix(norm, "~/.ssh/") ||
		strings.Contains(norm, "/.ssh/") || strings.HasSuffix(norm, "/.ssh") || norm == ".ssh" {
		return true
	}
	if strings.Contains(norm, "/.gnupg/") || strings.HasSuffix(norm, "/.gnupg") || norm == "~/.gnupg" {
		return true
	}
	if strings.HasSuffix(norm, "/.aws/credentials") || norm == "~/.aws/credentials" ||
		strings.HasSuffix(norm, "/.kube/config") || norm == "~/.kube/config" {
		return true
	}
	if strings.Contains(norm, "/keychains/") || strings.Contains(norm, "keychain") {
		base := norm[strings.LastIndexByte(norm, '/')+1:]
		if strings.Contains(norm, "/keychains/") || strings.HasSuffix(base, ".keychain") || strings.HasSuffix(base, ".keychain-db") || base == "keychain" {
			return true
		}
	}

	base := norm[strings.LastIndexByte(norm, '/')+1:]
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
	// Unexpanded home or environment root variables cannot safely resolve inside workspace.
	if target == "~" || strings.HasPrefix(target, "~/") || strings.HasPrefix(target, "$HOME") || strings.HasPrefix(target, "${HOME}") {
		if strings.HasPrefix(root, "~/") && strings.HasPrefix(target, root) {
			return false
		}
		return true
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

// matchPolicyPattern matches workspace patterns such as "read:*", "search:*",
// "shell:go test *", "git:push*", "edit:secrets/**", "tool:Edit", or bare names.
func matchPolicyPattern(pattern string, cat toolCategory, tool, cmd, target string) bool {
	p := strings.TrimSpace(pattern)
	if p == "" {
		return false
	}
	if idx := strings.IndexByte(p, ':'); idx > 0 {
		prefix := strings.ToLower(strings.TrimSpace(p[:idx]))
		body := strings.TrimSpace(p[idx+1:])
		switch prefix {
		case "read":
			return cat == catRead && (body == "*" || wildcardMatch(body, target) || wildcardMatchFold(body, tool))
		case "search":
			return cat == catSearch && (body == "*" || wildcardMatch(body, target) || wildcardMatchFold(body, tool))
		case "edit":
			return cat == catEdit && (body == "*" || body == "**" || wildcardMatch(body, target))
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
