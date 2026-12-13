package main

import (
	"bytes"
	"context"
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
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"time"

	"sshmon/mesh/agent"
	"sshmon/mesh/autopilot"
	"sshmon/mesh/conn"
	"sshmon/mesh/proto"
	"sshmon/mesh/worktree"
)

const (
	cliVersion = "1.5.0-m4"

	exitOK              = 0
	exitError           = 1
	exitUsage           = 2
	exitDenied          = 3
	exitUnavailable     = 4
	exitUpgradeRequired = 5

	envControlURL    = "AIRTTY_CONTROL_URL"
	envControlSocket = "AIRTTY_CONTROL_SOCKET"
	envControlToken  = "AIRTTY_CONTROL_TOKEN"
	envTrustFile     = "AIRTTY_TRUST_FILE"
	envDiffStoreFile = "AIRTTY_DIFF_COMMENTS_FILE"
	envRunStoreFile  = "AIRTTY_RUNS_FILE"
	envWorkspaceID   = "AIRTTY_WORKSPACE_ID"

	controlTokenHeader = "X-SSHMon-Control-Token"
	defaultHTTPTimeout = 10 * time.Second
	maxControlRespSize = 1024 * 1024
	maxPlanFileBytes   = 512 * 1024
)

type cliDeps struct {
	stdin         io.Reader
	stdout        io.Writer
	stderr        io.Writer
	getenv        func(string) string
	getwd         func() (string, error)
	userConfigDir func() (string, error)
	httpClient    *http.Client // optional test override; production uses Proxy: nil loopback transport
	now           func() time.Time
}

type cliEnvelope struct {
	OK              bool      `json:"ok"`
	Data            any       `json:"data,omitempty"`
	Error           *cliError `json:"error,omitempty"`
	ProtocolVersion string    `json:"protocolVersion"`
}

type cliError struct {
	Code    string `json:"code"`
	Message string `json:"message"`
}

type globalOpts struct {
	jsonOut      bool
	targetNode   string
	controlURL   string
	controlSock  string
	controlToken string
}

// newLoopbackHTTPTransport builds a dedicated loopback-only http.Transport.
//
// N10 HARD INVARIANT: Proxy is explicitly set to nil (never http.ProxyFromEnvironment)
// and user proxy environment variables (HTTP_PROXY / HTTPS_PROXY / NO_PROXY) are
// never mutated. Every dialed IP is validated to be strictly loopback.
func newLoopbackHTTPTransport() *http.Transport {
	dialer := &net.Dialer{
		Timeout:   5 * time.Second,
		KeepAlive: 30 * time.Second,
	}
	return &http.Transport{
		Proxy:                 nil,
		DialContext:           strictLoopbackDialContext(dialer),
		ForceAttemptHTTP2:     false,
		MaxIdleConns:          4,
		IdleConnTimeout:       30 * time.Second,
		ExpectContinueTimeout: 1 * time.Second,
	}
}

func newUnixSocketHTTPTransport(socketPath string) *http.Transport {
	dialer := &net.Dialer{Timeout: 5 * time.Second}
	return &http.Transport{
		Proxy: nil,
		DialContext: func(ctx context.Context, _, _ string) (net.Conn, error) {
			return dialer.DialContext(ctx, "unix", socketPath)
		},
		ForceAttemptHTTP2:     false,
		MaxIdleConns:          2,
		IdleConnTimeout:       30 * time.Second,
		ExpectContinueTimeout: 1 * time.Second,
	}
}

var (
	loopbackV4 = netip.MustParseAddr("127.0.0.1")
	loopbackV6 = netip.MustParseAddr("::1")
)

func isStrictLoopbackIP(ip netip.Addr) bool {
	return ip.IsValid() && !ip.Is4In6() && ip.Zone() == "" && (ip == loopbackV4 || ip == loopbackV6)
}

func strictLoopbackDialContext(dialer *net.Dialer) func(ctx context.Context, network, address string) (net.Conn, error) {
	return func(ctx context.Context, network, address string) (net.Conn, error) {
		host, port, err := net.SplitHostPort(address)
		if err != nil {
			return nil, fmt.Errorf("invalid loopback address %q: %w", address, err)
		}
		ip, err := netip.ParseAddr(strings.Trim(host, "[]"))
		if err != nil || !isStrictLoopbackIP(ip) {
			return nil, fmt.Errorf("refusing non-loopback control target %q", host)
		}
		return dialer.DialContext(ctx, network, net.JoinHostPort(ip.String(), port))
	}
}

func validateLoopbackControlURL(raw string) (*url.URL, error) {
	u, err := url.Parse(strings.TrimSpace(raw))
	if err != nil {
		return nil, fmt.Errorf("invalid --control-url: %w", err)
	}
	if u.Scheme != "http" {
		return nil, fmt.Errorf("invalid --control-url scheme %q: only http loopback is permitted", u.Scheme)
	}
	if u.User != nil {
		return nil, errors.New("--control-url must not embed credentials")
	}
	host := u.Hostname()
	ip, err := netip.ParseAddr(host)
	if err != nil || !isStrictLoopbackIP(ip) {
		return nil, fmt.Errorf("refusing non-loopback --control-url host %q (use 127.0.0.1 or [::1])", host)
	}
	portStr := u.Port()
	if portStr == "" {
		return nil, errors.New("--control-url requires an explicit port")
	}
	port, err := strconv.Atoi(portStr)
	if err != nil || port <= 0 || port > 65535 {
		return nil, fmt.Errorf("invalid --control-url port %q (expected 1..65535)", portStr)
	}
	return u, nil
}

func newLoopbackHTTPClient(timeout time.Duration) *http.Client {
	if timeout <= 0 {
		timeout = defaultHTTPTimeout
	}
	return &http.Client{
		Transport: newLoopbackHTTPTransport(),
		Timeout:   timeout,
		CheckRedirect: func(*http.Request, []*http.Request) error {
			return http.ErrUseLastResponse
		},
	}
}

func newUnixSocketHTTPClient(sockPath string, timeout time.Duration) *http.Client {
	if timeout <= 0 {
		timeout = defaultHTTPTimeout
	}
	return &http.Client{
		Transport: newUnixSocketHTTPTransport(sockPath),
		Timeout:   timeout,
		CheckRedirect: func(*http.Request, []*http.Request) error {
			return http.ErrUseLastResponse
		},
	}
}

func main() {
	code := run(context.Background(), os.Args[1:], cliDeps{
		stdin:         os.Stdin,
		stdout:        os.Stdout,
		stderr:        os.Stderr,
		getenv:        os.Getenv,
		getwd:         os.Getwd,
		userConfigDir: os.UserConfigDir,
		now:           time.Now,
	})
	os.Exit(code)
}

func fillDefaultDeps(d cliDeps) cliDeps {
	if d.stdin == nil {
		d.stdin = bytes.NewReader(nil)
	}
	if d.stdout == nil {
		d.stdout = io.Discard
	}
	if d.stderr == nil {
		d.stderr = io.Discard
	}
	if d.getenv == nil {
		d.getenv = func(string) string { return "" }
	}
	if d.getwd == nil {
		d.getwd = os.Getwd
	}
	if d.userConfigDir == nil {
		d.userConfigDir = os.UserConfigDir
	}
	if d.now == nil {
		d.now = time.Now
	}
	return d
}

func run(ctx context.Context, args []string, deps cliDeps) int {
	deps = fillDefaultDeps(deps)
	g := globalOpts{
		targetNode:   "local",
		controlURL:   strings.TrimSpace(deps.getenv(envControlURL)),
		controlSock:  strings.TrimSpace(deps.getenv(envControlSocket)),
		controlToken: strings.TrimSpace(deps.getenv(envControlToken)),
	}

	// Quick scan for --json anywhere before "--" so usage errors also respect --json.
	g.jsonOut = hasFlag(args, "--json")

	// Extract leading global flags before the top-level command.
	rest, err := consumeLeadingGlobals(args, &g)
	if err != nil {
		return writeFailure(deps, g.jsonOut, exitUsage, "invalid_usage", err.Error())
	}
	if len(rest) == 0 || rest[0] == "-h" || rest[0] == "--help" || rest[0] == "help" {
		return writeHelp(deps, g.jsonOut)
	}

	cmd := rest[0]
	subArgs := rest[1:]

	switch cmd {
	case "version", "--version":
		data := map[string]string{
			"name":            proto.BrandSlug,
			"version":         cliVersion,
			"protocolVersion": proto.ControlProtocolVersion,
		}
		return writeSuccess(deps, g.jsonOut, data, fmt.Sprintf("%s %s (protocol %s)\n", proto.BrandSlug, cliVersion, proto.ControlProtocolVersion))
	case "policy":
		return runPolicy(ctx, subArgs, g, deps)
	case "autopilot":
		return runAutopilot(ctx, subArgs, g, deps)
	case "ws":
		return runWorkspace(ctx, subArgs, g, deps)
	case "diff":
		return runDiff(ctx, subArgs, g, deps)
	case "run":
		return runOrchestrationRun(ctx, subArgs, g, deps)
	case "dispatch":
		return runOrchestrationDispatch(ctx, subArgs, g, deps)
	case "ask":
		return runOrchestrationAsk(ctx, subArgs, g, deps)
	case "node":
		return runNode(ctx, subArgs, g, deps)
	case "term":
		return runTerm(ctx, subArgs, g, deps)
	case "sftp":
		return runSFTP(ctx, subArgs, g, deps)
	case "skills":
		return runSkills(subArgs, g, deps)
	case "transcript":
		return runTranscript(ctx, subArgs, g, deps)
	case "sandbox":
		return runSandbox(ctx, subArgs, g, deps)
	case "audit":
		return runAudit(ctx, subArgs, g, deps)
	case "team":
		return runTeam(ctx, subArgs, g, deps)
	default:
		return writeFailure(deps, g.jsonOut, exitUsage, "unknown_command", fmt.Sprintf("unknown command %q (run `airtty --help`)", cmd))
	}
}

func bindCommonFlags(fs *flag.FlagSet, g *globalOpts) {
	fs.BoolVar(&g.jsonOut, "json", g.jsonOut, "emit compact single-line JSON envelope")
	fs.StringVar(&g.targetNode, "on", g.targetNode, "target node id, 'local', or 'auto'")
	fs.StringVar(&g.controlURL, "control-url", g.controlURL, "local loopback daemon HTTP URL")
	fs.StringVar(&g.controlSock, "control-sock", g.controlSock, "local daemon Unix socket path")
	fs.StringVar(&g.controlSock, "control-socket", g.controlSock, "alias for --control-sock")
	fs.StringVar(&g.controlToken, "control-token", g.controlToken, "local daemon control token")
}

func validateTargetNode(node string) (string, error) {
	n := strings.TrimSpace(node)
	if n == "" {
		return "local", nil
	}
	if strings.ContainsAny(n, "\x00\r\n \t/\\") {
		return "", fmt.Errorf("invalid --on target %q", node)
	}
	return n, nil
}

func parseSubFlags(name string, rawArgs []string, fs *flag.FlagSet, valueFlags map[string]bool) ([]string, error) {
	fs.SetOutput(io.Discard)
	reordered := reorderFlags(rawArgs, valueFlags)
	if err := fs.Parse(reordered); err != nil {
		return nil, fmt.Errorf("%s: %w", name, err)
	}
	return fs.Args(), nil
}

func reorderFlags(args []string, valueFlags map[string]bool) []string {
	var flagsPart, posPart []string
	hasDoubleDash := false
	for i := 0; i < len(args); i++ {
		a := args[i]
		if a == "--" {
			hasDoubleDash = true
			posPart = append(posPart, args[i+1:]...)
			break
		}
		if strings.HasPrefix(a, "-") && a != "-" {
			flagsPart = append(flagsPart, a)
			if !strings.Contains(a, "=") {
				key := strings.TrimLeft(a, "-")
				if valueFlags[key] && i+1 < len(args) {
					i++
					flagsPart = append(flagsPart, args[i])
				}
			}
			continue
		}
		posPart = append(posPart, a)
	}
	if hasDoubleDash {
		return append(append(flagsPart, "--"), posPart...)
	}
	return append(flagsPart, posPart...)
}

func hasFlag(args []string, target string) bool {
	alt := ""
	if strings.HasPrefix(target, "--") {
		alt = target[1:]
	}
	for _, a := range args {
		if a == "--" {
			return false
		}
		if a == target || a == target+"=true" || (alt != "" && (a == alt || a == alt+"=true")) {
			return true
		}
	}
	return false
}

func consumeLeadingGlobals(args []string, g *globalOpts) ([]string, error) {
	i := 0
	for i < len(args) {
		a := args[i]
		if a == "--" {
			return args[i+1:], nil
		}
		switch {
		case a == "--json" || a == "-json":
			g.jsonOut = true
			i++
		case a == "--json=true":
			g.jsonOut = true
			i++
		case a == "--json=false":
			g.jsonOut = false
			i++
		case a == "--on" || a == "-on":
			if i+1 >= len(args) {
				return nil, errors.New("flag --on requires a value")
			}
			g.targetNode = args[i+1]
			i += 2
		case strings.HasPrefix(a, "--on="):
			g.targetNode = strings.TrimPrefix(a, "--on=")
			i++
		case a == "--control-url":
			if i+1 >= len(args) {
				return nil, errors.New("flag --control-url requires a value")
			}
			g.controlURL = args[i+1]
			i += 2
		case strings.HasPrefix(a, "--control-url="):
			g.controlURL = strings.TrimPrefix(a, "--control-url=")
			i++
		case a == "--control-sock" || a == "--control-socket":
			if i+1 >= len(args) {
				return nil, fmt.Errorf("flag %s requires a value", a)
			}
			g.controlSock = args[i+1]
			i += 2
		case strings.HasPrefix(a, "--control-sock="):
			g.controlSock = strings.TrimPrefix(a, "--control-sock=")
			i++
		case strings.HasPrefix(a, "--control-socket="):
			g.controlSock = strings.TrimPrefix(a, "--control-socket=")
			i++
		case a == "--control-token":
			if i+1 >= len(args) {
				return nil, errors.New("flag --control-token requires a value")
			}
			g.controlToken = args[i+1]
			i += 2
		case strings.HasPrefix(a, "--control-token="):
			g.controlToken = strings.TrimPrefix(a, "--control-token=")
			i++
		default:
			return args[i:], nil
		}
	}
	return nil, nil
}

func resolveRepoRoot(repoFlag string, deps cliDeps) (string, error) {
	if strings.TrimSpace(repoFlag) != "" {
		return filepath.Abs(strings.TrimSpace(repoFlag))
	}
	return deps.getwd()
}

func resolveTrustFilePath(flagPath string, deps cliDeps) (string, error) {
	if p := strings.TrimSpace(flagPath); p != "" {
		return p, nil
	}
	if p := strings.TrimSpace(deps.getenv(envTrustFile)); p != "" {
		return p, nil
	}
	base, err := deps.userConfigDir()
	if err != nil {
		return "", fmt.Errorf("resolve user config dir: %w", err)
	}
	return filepath.Join(base, proto.BrandSlug, "config-trust.json"), nil
}

func loadOptionalRepoConfig(repoRoot string) (*worktree.Config, []byte, bool, error) {
	cfg, raw, err := worktree.LoadConfig(repoRoot)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return nil, nil, false, nil
		}
		return nil, nil, false, err
	}
	return &cfg, raw, true, nil
}

// --- policy check|list ---

func runPolicy(_ context.Context, args []string, g globalOpts, deps cliDeps) int {
	if len(args) == 0 {
		return writeFailure(deps, g.jsonOut, exitUsage, "missing_subcommand", "usage: airtty policy <check|list> [flags]")
	}
	sub := args[0]
	subArgs := args[1:]

	switch sub {
	case "check":
		fs := flag.NewFlagSet("policy check", flag.ContinueOnError)
		bindCommonFlags(fs, &g)
		var toolName, targetPath, wsID, repoFlag, preset string
		var failOnEscalate bool
		fs.StringVar(&toolName, "tool", "shell", "tool name (shell, read, write, edit, search, git)")
		fs.StringVar(&targetPath, "path", "", "optional target path")
		fs.StringVar(&wsID, "ws", "", "optional workspace id")
		fs.StringVar(&repoFlag, "repo", "", "repository root containing optional airtty.yaml")
		fs.StringVar(&preset, "preset", "", "override preset (balanced|strict)")
		fs.BoolVar(&failOnEscalate, "fail-on-escalate", false, "exit with code 3 when verdict is tier_c_escalate")

		pos, err := parseSubFlags("policy check", subArgs, fs, map[string]bool{
			"on": true, "control-url": true, "control-sock": true, "control-socket": true, "control-token": true,
			"tool": true, "path": true, "ws": true, "repo": true, "preset": true,
		})
		if err != nil {
			return writeFailure(deps, g.jsonOut, exitUsage, "invalid_flags", err.Error())
		}
		targetNode, err := validateTargetNode(g.targetNode)
		if err != nil {
			return writeFailure(deps, g.jsonOut, exitUsage, "invalid_node", err.Error())
		}
		cmdStr := strings.TrimSpace(strings.Join(pos, " "))
		if cmdStr == "" && strings.TrimSpace(targetPath) == "" {
			return writeFailure(deps, g.jsonOut, exitUsage, "missing_command", "usage: airtty policy check <cmd> [--tool shell] [--json]")
		}
		repoRoot, err := resolveRepoRoot(repoFlag, deps)
		if err != nil {
			return writeFailure(deps, g.jsonOut, exitError, "repo_error", err.Error())
		}
		cfg, _, hasCfg, err := loadOptionalRepoConfig(repoRoot)
		if err != nil {
			return writeFailure(deps, g.jsonOut, exitError, "invalid_config", err.Error())
		}
		var overlay *agent.WorkspacePolicyRules
		if hasCfg {
			overlay = cfg.WorkspacePolicyRules()
		}
		if p := strings.ToLower(strings.TrimSpace(preset)); p != "" {
			if p == "yolo" || (p != "balanced" && p != "strict") {
				return writeFailure(deps, g.jsonOut, exitUsage, "invalid_preset", fmt.Sprintf("invalid preset %q (allowed: balanced, strict)", preset))
			}
			if overlay == nil {
				overlay = &agent.WorkspacePolicyRules{}
			}
			overlay.Preset = p
		}

		pe := agent.NewPolicyEngine()
		verdict := pe.EvaluateForWorkspace(wsID, toolName, cmdStr, targetPath, repoRoot, overlay)
		payload := map[string]any{
			"targetNode":             targetNode,
			"workspaceId":            wsID,
			"tool":                   toolName,
			"commandPreviewRedacted": proto.RedactPreview(cmdStr, proto.DefaultMaxPreviewRunes),
			"targetPath":             targetPath,
			"configLoaded":           hasCfg,
			"verdict":                verdict,
		}
		human := fmt.Sprintf("tier=%s risk=%s allowAuto=%t rule=%s reason=%s\n",
			verdict.Tier, verdict.RiskLevel, verdict.AllowAuto, verdict.RuleID, verdict.Reason)
		code := writeSuccess(deps, g.jsonOut, payload, human)
		if code == exitOK && failOnEscalate && verdict.Tier == proto.PolicyTierCEscalate {
			return exitDenied
		}
		return code

	case "list":
		fs := flag.NewFlagSet("policy list", flag.ContinueOnError)
		bindCommonFlags(fs, &g)
		var repoFlag, wsID string
		fs.StringVar(&repoFlag, "repo", "", "repository root containing optional airtty.yaml")
		fs.StringVar(&wsID, "ws", "", "optional workspace id")
		if _, err := parseSubFlags("policy list", subArgs, fs, map[string]bool{
			"on": true, "control-url": true, "control-sock": true, "control-socket": true, "control-token": true,
			"repo": true, "ws": true,
		}); err != nil {
			return writeFailure(deps, g.jsonOut, exitUsage, "invalid_flags", err.Error())
		}
		targetNode, err := validateTargetNode(g.targetNode)
		if err != nil {
			return writeFailure(deps, g.jsonOut, exitUsage, "invalid_node", err.Error())
		}
		repoRoot, err := resolveRepoRoot(repoFlag, deps)
		if err != nil {
			return writeFailure(deps, g.jsonOut, exitError, "repo_error", err.Error())
		}
		cfg, raw, hasCfg, err := loadOptionalRepoConfig(repoRoot)
		if err != nil {
			return writeFailure(deps, g.jsonOut, exitError, "invalid_config", err.Error())
		}
		effective := worktree.DefaultConfig().AutoApproval
		var findings []worktree.RiskFinding
		sha := ""
		if hasCfg {
			effective = cfg.AutoApproval
			findings = worktree.ScanRiskyRules(*cfg)
			sha = worktree.ComputeConfigSHA256(raw)
		}
		tiers := []map[string]string{
			{"tier": string(proto.PolicyTierAAuto), "defaultAction": "auto_approve", "description": "Read-only inspection, search, format/lint, unit tests, safe worktree ops"},
			{"tier": string(proto.PolicyTierBAsk), "defaultAction": "ask_scoped", "description": "Dependency installation, CI/build config edits, non-allowlisted scripts"},
			{"tier": string(proto.PolicyTierCEscalate), "defaultAction": "mandatory_human_signoff", "description": "git push, destructive rm, deployments, secrets/.env writes (non-overridable)"},
		}
		payload := map[string]any{
			"targetNode":    targetNode,
			"workspaceId":   wsID,
			"repoRoot":      repoRoot,
			"configLoaded":  hasCfg,
			"configSha256":  sha,
			"autoApproval":  effective,
			"tiers":         tiers,
			"riskyFindings": findings,
		}
		var b strings.Builder
		fmt.Fprintf(&b, "preset=%s configLoaded=%t allow=%d ask=%d alwaysEscalate=%d riskyFindings=%d\n",
			effective.Preset, hasCfg, len(effective.Allow), len(effective.Ask), len(effective.AlwaysEscalate), len(findings))
		return writeSuccess(deps, g.jsonOut, payload, b.String())

	default:
		return writeFailure(deps, g.jsonOut, exitUsage, "unknown_subcommand", fmt.Sprintf("unknown policy subcommand %q (expected check|list)", sub))
	}
}

// --- autopilot plan|validate ---

func runAutopilot(_ context.Context, args []string, g globalOpts, deps cliDeps) int {
	if len(args) == 0 {
		return writeFailure(deps, g.jsonOut, exitUsage, "missing_subcommand", "usage: airtty autopilot <plan|validate> [flags]")
	}
	sub := args[0]
	subArgs := args[1:]

	switch sub {
	case "plan":
		fs := flag.NewFlagSet("autopilot plan", flag.ContinueOnError)
		bindCommonFlags(fs, &g)
		var repoFlag, trustFile, agentFlag, runID string
		var maxRetries, maxMinutes int
		var autoStartMulti, yes bool
		fs.StringVar(&repoFlag, "repo", "", "repository root containing optional airtty.yaml")
		fs.StringVar(&trustFile, "trust-file", "", "path to trust store JSON file (gates airtty.yaml autoStartMulti)")
		fs.StringVar(&agentFlag, "agent", "", "default agent kind (claude|codex|gemini|agy|opencode)")
		fs.StringVar(&runID, "run-id", "", "optional deterministic run id")
		fs.IntVar(&maxRetries, "max-retries", -1, "bounded self-heal retry limit (0..5)")
		fs.IntVar(&maxMinutes, "max-minutes", -1, "max run duration in minutes (1..1440)")
		fs.BoolVar(&autoStartMulti, "auto-start-multi", false, "skip plan approval for multi-module plans")
		fs.BoolVar(&yes, "yes", false, "pre-approve generated plan")

		pos, err := parseSubFlags("autopilot plan", subArgs, fs, map[string]bool{
			"on": true, "control-url": true, "control-sock": true, "control-socket": true, "control-token": true,
			"repo": true, "trust-file": true, "agent": true, "run-id": true, "max-retries": true, "max-minutes": true,
		})
		if err != nil {
			return writeFailure(deps, g.jsonOut, exitUsage, "invalid_flags", err.Error())
		}
		targetNode, err := validateTargetNode(g.targetNode)
		if err != nil {
			return writeFailure(deps, g.jsonOut, exitUsage, "invalid_node", err.Error())
		}
		goal := strings.TrimSpace(strings.Join(pos, " "))
		if goal == "" {
			return writeFailure(deps, g.jsonOut, exitUsage, "missing_goal", "usage: airtty autopilot plan \"<goal>\" [--on <node|auto>] [--json]")
		}

		repoRoot, err := resolveRepoRoot(repoFlag, deps)
		if err != nil {
			return writeFailure(deps, g.jsonOut, exitError, "repo_error", err.Error())
		}
		baseCfg := worktree.DefaultConfig()
		cfgLoaded := false
		cfgTrusted := false
		if cfg, raw, hasCfg, cerr := loadOptionalRepoConfig(repoRoot); cerr != nil {
			return writeFailure(deps, g.jsonOut, exitError, "invalid_config", cerr.Error())
		} else if hasCfg {
			baseCfg = *cfg
			cfgLoaded = true
			if tfPath, terr := resolveTrustFilePath(trustFile, deps); terr == nil {
				if tres, checkErr := worktree.NewConfigTrustStore(tfPath).Check(repoRoot, raw); checkErr == nil && tres.Status == worktree.TrustStatusTrusted {
					cfgTrusted = true
				}
			}
		}

		effectiveAutoStartMulti := autoStartMulti || (cfgTrusted && baseCfg.Autopilot.AutoStartMulti)
		spec := autopilot.RunSpec{
			RunID:           runID,
			Goal:            goal,
			RepoRoot:        repoRoot,
			PreferredNode:   targetNode,
			AutoStartSimple: baseCfg.Autopilot.AutoStartSimple,
			AutoStartMulti:  effectiveAutoStartMulti,
			MaxRetries:      baseCfg.Autopilot.MaxRetries,
			DisableRetry:    baseCfg.Autopilot.MaxRetries == 0,
			MaxRunDuration:  time.Duration(baseCfg.Autopilot.MaxRunMinutes) * time.Minute,
		}
		if maxRetries >= 0 {
			if maxRetries > autopilot.MaxRetriesCap {
				return writeFailure(deps, g.jsonOut, exitUsage, "invalid_retries", fmt.Sprintf("--max-retries must be <= %d", autopilot.MaxRetriesCap))
			}
			spec.MaxRetries = maxRetries
			spec.DisableRetry = maxRetries == 0
		}
		if maxMinutes >= 0 {
			if maxMinutes < 1 || maxMinutes > worktree.MaxRunMinutesCap {
				return writeFailure(deps, g.jsonOut, exitUsage, "invalid_duration", fmt.Sprintf("--max-minutes must be between 1 and %d", worktree.MaxRunMinutesCap))
			}
			spec.MaxRunDuration = time.Duration(maxMinutes) * time.Minute
		}

		agentKind := proto.AgentKind(strings.ToLower(strings.TrimSpace(agentFlag)))
		if agentKind == "" {
			cand := proto.AgentKind(baseCfg.DefaultAgent)
			if cand.Valid() && cand != proto.AgentKindNone {
				agentKind = cand
			} else {
				agentKind = proto.AgentKindClaude
			}
		}

		plan, err := autopilot.BuildHeuristicPlan(spec, agentKind, deps.now())
		if err != nil {
			return writeFailure(deps, g.jsonOut, exitError, "plan_error", err.Error())
		}
		if yes {
			plan.ApprovePlan("cli_flag_yes", deps.now())
		}
		card, err := plan.PlanCard()
		if err != nil {
			return writeFailure(deps, g.jsonOut, exitError, "plan_error", err.Error())
		}
		payload := map[string]any{
			"configLoaded":  cfgLoaded,
			"configTrusted": cfgTrusted,
			"card":          card,
			"plan":          plan,
		}
		var b strings.Builder
		fmt.Fprintf(&b, "runId=%s mode=%s subtasks=%d requiresApproval=%t on=%s maxRetries=%d\n",
			card.RunID, card.Mode, card.SubtaskCount, card.RequiresApproval, targetNode, card.MaxRetries)
		for wi, w := range card.Waves {
			ids := make([]string, len(w))
			for i, item := range w {
				ids[i] = item.ID
			}
			fmt.Fprintf(&b, "  wave %d: %s\n", wi+1, strings.Join(ids, ", "))
		}
		return writeSuccess(deps, g.jsonOut, payload, b.String())

	case "validate":
		fs := flag.NewFlagSet("autopilot validate", flag.ContinueOnError)
		bindCommonFlags(fs, &g)
		var filePath string
		fs.StringVar(&filePath, "file", "", "path to RunPlan JSON file (or '-' for stdin)")
		pos, err := parseSubFlags("autopilot validate", subArgs, fs, map[string]bool{
			"on": true, "control-url": true, "control-sock": true, "control-socket": true, "control-token": true,
			"file": true,
		})
		if err != nil {
			return writeFailure(deps, g.jsonOut, exitUsage, "invalid_flags", err.Error())
		}
		if filePath == "" && len(pos) == 1 {
			filePath = pos[0]
		}
		if strings.TrimSpace(filePath) == "" {
			return writeFailure(deps, g.jsonOut, exitUsage, "missing_file", "usage: airtty autopilot validate --file <plan.json|-> [--json]")
		}
		var raw []byte
		if filePath == "-" {
			raw, err = io.ReadAll(io.LimitReader(deps.stdin, maxPlanFileBytes+1))
		} else {
			f, oerr := os.Open(filePath)
			if oerr != nil {
				err = oerr
			} else {
				fst, serr := f.Stat()
				if serr != nil {
					err = serr
				} else if !fst.Mode().IsRegular() {
					err = fmt.Errorf("plan file %q must be a regular file", filePath)
				} else {
					raw, err = io.ReadAll(io.LimitReader(f, maxPlanFileBytes+1))
				}
				_ = f.Close()
			}
		}
		if err != nil {
			return writeFailure(deps, g.jsonOut, exitError, "read_error", err.Error())
		}
		if len(raw) > maxPlanFileBytes {
			return writeFailure(deps, g.jsonOut, exitError, "plan_too_large", "plan file exceeds max allowed size")
		}
		var plan autopilot.RunPlan
		dec := json.NewDecoder(bytes.NewReader(raw))
		dec.DisallowUnknownFields()
		if err := dec.Decode(&plan); err != nil {
			return writeFailure(deps, g.jsonOut, exitError, "invalid_json", fmt.Sprintf("decode plan JSON: %v", err))
		}
		var trailing any
		if err := dec.Decode(&trailing); !errors.Is(err, io.EOF) {
			return writeFailure(deps, g.jsonOut, exitError, "invalid_json", "unexpected trailing data after plan JSON document")
		}
		if err := plan.Validate(); err != nil {
			return writeFailure(deps, g.jsonOut, exitError, "invalid_plan", err.Error())
		}
		order, err := plan.TopologicalSort()
		if err != nil {
			return writeFailure(deps, g.jsonOut, exitError, "invalid_plan", err.Error())
		}
		card, err := plan.PlanCard()
		if err != nil {
			return writeFailure(deps, g.jsonOut, exitError, "invalid_plan", err.Error())
		}
		orderIDs := make([]string, len(order))
		for i, st := range order {
			orderIDs[i] = st.ID
		}
		payload := map[string]any{
			"valid":            true,
			"runId":            plan.Spec.RunID,
			"isSimple":         plan.IsSimple(),
			"requiresApproval": plan.NeedsPlanApproval(),
			"topologicalOrder": orderIDs,
			"waveCount":        len(card.Waves),
			"card":             card,
		}
		human := fmt.Sprintf("valid=true runId=%s subtasks=%d waves=%d order=%s\n",
			plan.Spec.RunID, len(orderIDs), len(card.Waves), strings.Join(orderIDs, "->"))
		return writeSuccess(deps, g.jsonOut, payload, human)

	default:
		return writeFailure(deps, g.jsonOut, exitUsage, "unknown_subcommand", fmt.Sprintf("unknown autopilot subcommand %q (expected plan|validate)", sub))
	}
}

// --- ws list|trust|check-config ---

func runWorkspace(ctx context.Context, args []string, g globalOpts, deps cliDeps) int {
	if len(args) == 0 {
		return writeFailure(deps, g.jsonOut, exitUsage, "missing_subcommand", "usage: airtty ws <list|trust|check-config|handoff> [flags]")
	}
	sub := args[0]
	subArgs := args[1:]

	switch sub {
	case "list":
		fs := flag.NewFlagSet("ws list", flag.ContinueOnError)
		bindCommonFlags(fs, &g)
		var repoFlag string
		fs.StringVar(&repoFlag, "repo", "", "repository root")
		if _, err := parseSubFlags("ws list", subArgs, fs, map[string]bool{
			"on": true, "control-url": true, "control-sock": true, "control-socket": true, "control-token": true,
			"repo": true,
		}); err != nil {
			return writeFailure(deps, g.jsonOut, exitUsage, "invalid_flags", err.Error())
		}
		targetNode, err := validateTargetNode(g.targetNode)
		if err != nil {
			return writeFailure(deps, g.jsonOut, exitUsage, "invalid_node", err.Error())
		}
		repoRoot, err := resolveRepoRoot(repoFlag, deps)
		if err != nil {
			return writeFailure(deps, g.jsonOut, exitError, "repo_error", err.Error())
		}
		mgr := worktree.NewManager()
		list, err := mgr.List(ctx, repoRoot)
		if err != nil {
			return writeFailure(deps, g.jsonOut, exitError, "worktree_list_failed", err.Error())
		}
		if list == nil {
			list = []worktree.WorktreeInfo{}
		}
		payload := map[string]any{
			"targetNode": targetNode,
			"repoRoot":   repoRoot,
			"count":      len(list),
			"worktrees":  list,
		}
		var b strings.Builder
		for _, wt := range list {
			role := "linked"
			if wt.IsMain {
				role = "main"
			}
			fmt.Fprintf(&b, "%s\t%s\t%s\t%s\t%s\n", wt.ID, role, wt.State, wt.Branch, wt.Path)
		}
		return writeSuccess(deps, g.jsonOut, payload, b.String())

	case "check-config":
		fs := flag.NewFlagSet("ws check-config", flag.ContinueOnError)
		bindCommonFlags(fs, &g)
		var repoFlag, trustFile string
		var requireTrusted bool
		fs.StringVar(&repoFlag, "repo", "", "repository root containing airtty.yaml")
		fs.StringVar(&trustFile, "trust-file", "", "path to trust store JSON file")
		fs.BoolVar(&requireTrusted, "require-trusted", false, "exit with code 3 when airtty.yaml is untrusted or changed")
		if _, err := parseSubFlags("ws check-config", subArgs, fs, map[string]bool{
			"on": true, "control-url": true, "control-sock": true, "control-socket": true, "control-token": true,
			"repo": true, "trust-file": true,
		}); err != nil {
			return writeFailure(deps, g.jsonOut, exitUsage, "invalid_flags", err.Error())
		}
		repoRoot, err := resolveRepoRoot(repoFlag, deps)
		if err != nil {
			return writeFailure(deps, g.jsonOut, exitError, "repo_error", err.Error())
		}
		cfg, raw, err := worktree.LoadConfig(repoRoot)
		if err != nil {
			return writeFailure(deps, g.jsonOut, exitError, "invalid_config", err.Error())
		}
		tfPath, err := resolveTrustFilePath(trustFile, deps)
		if err != nil {
			return writeFailure(deps, g.jsonOut, exitError, "trust_store_error", err.Error())
		}
		store := worktree.NewConfigTrustStore(tfPath)
		trustRes, err := store.Check(repoRoot, raw)
		if err != nil {
			return writeFailure(deps, g.jsonOut, exitError, "trust_store_error", err.Error())
		}
		findings := worktree.ScanRiskyRules(cfg)
		if findings == nil {
			findings = []worktree.RiskFinding{}
		}
		payload := map[string]any{
			"valid":         true,
			"repoRoot":      trustRes.RepoRoot,
			"sha256":        trustRes.CurrentSHA256,
			"trust":         trustRes,
			"config":        cfg,
			"riskyFindings": findings,
		}
		human := fmt.Sprintf("valid=true trust=%s sha256=%s preset=%s riskyFindings=%d\n",
			trustRes.Status, trustRes.CurrentSHA256, cfg.AutoApproval.Preset, len(findings))
		code := writeSuccess(deps, g.jsonOut, payload, human)
		if code == exitOK && requireTrusted && trustRes.Status != worktree.TrustStatusTrusted {
			return exitDenied
		}
		return code

	case "trust":
		fs := flag.NewFlagSet("ws trust", flag.ContinueOnError)
		bindCommonFlags(fs, &g)
		var repoFlag, trustFile string
		var revoke bool
		fs.StringVar(&repoFlag, "repo", "", "repository root containing airtty.yaml")
		fs.StringVar(&trustFile, "trust-file", "", "path to trust store JSON file")
		fs.BoolVar(&revoke, "revoke", false, "revoke trust for this repository")
		if _, err := parseSubFlags("ws trust", subArgs, fs, map[string]bool{
			"on": true, "control-url": true, "control-sock": true, "control-socket": true, "control-token": true,
			"repo": true, "trust-file": true,
		}); err != nil {
			return writeFailure(deps, g.jsonOut, exitUsage, "invalid_flags", err.Error())
		}
		repoRoot, err := resolveRepoRoot(repoFlag, deps)
		if err != nil {
			return writeFailure(deps, g.jsonOut, exitError, "repo_error", err.Error())
		}
		tfPath, err := resolveTrustFilePath(trustFile, deps)
		if err != nil {
			return writeFailure(deps, g.jsonOut, exitError, "trust_store_error", err.Error())
		}
		store := worktree.NewConfigTrustStore(tfPath)
		if revoke {
			if err := store.Revoke(repoRoot); err != nil {
				return writeFailure(deps, g.jsonOut, exitError, "trust_store_error", err.Error())
			}
			payload := map[string]any{"repoRoot": repoRoot, "revoked": true}
			return writeSuccess(deps, g.jsonOut, payload, fmt.Sprintf("revoked trust for %s\n", repoRoot))
		}
		cfg, raw, err := worktree.LoadConfig(repoRoot)
		if err != nil {
			return writeFailure(deps, g.jsonOut, exitError, "invalid_config", err.Error())
		}
		findings := worktree.ScanRiskyRules(cfg)
		entry, err := store.Trust(repoRoot, raw)
		if err != nil {
			return writeFailure(deps, g.jsonOut, exitError, "trust_store_error", err.Error())
		}
		payload := map[string]any{
			"trusted":       true,
			"entry":         entry,
			"riskyFindings": findings,
		}
		human := fmt.Sprintf("trusted %s sha256=%s riskyFindings=%d\n", entry.RepoRoot, entry.SHA256, len(findings))
		return writeSuccess(deps, g.jsonOut, payload, human)

	case "handoff":
		return runWorkspaceHandoff(ctx, subArgs, g, deps)

	default:
		return writeFailure(deps, g.jsonOut, exitUsage, "unknown_subcommand", fmt.Sprintf("unknown ws subcommand %q (expected list|trust|check-config|handoff)", sub))
	}
}

const helloPath = "/v1/conn/hello"

func controlObject(ctx context.Context, g globalOpts, deps cliDeps, path string, query url.Values) (map[string]any, bool, error) {
	raw, configured, err := doControlJSONRequest(ctx, g, deps, http.MethodGet, path, query, nil)
	if !configured || err != nil {
		return nil, configured, err
	}
	var obj map[string]any
	if err := json.Unmarshal(raw, &obj); err != nil {
		return nil, true, fmt.Errorf("decode control response %s: %w", path, err)
	}
	return obj, true, nil
}

func writeControlFailure(deps cliDeps, g globalOpts, err error) int {
	var api conn.APIError
	if errors.As(err, &api) && api.Code == conn.ErrCodeUpgradeRequired {
		target := map[string]string{
			"app":       "the AirTTY CLI",
			"localNetd": "AirTTY on this device",
			"peerNetd":  "AirTTY on the remote device",
		}[api.Upgrade.Target]
		return writeFailureSecret(deps, g.jsonOut, exitUpgradeRequired, string(api.Code),
			fmt.Sprintf("Incompatible control protocol. Update %s to support version %s.", target, api.Upgrade.RequiredVersion), g.controlToken)
	}
	return writeFailureSecret(deps, g.jsonOut, exitUnavailable, "daemon_unavailable", err.Error(), g.controlToken)
}

func localUpgrade(missing ...string) error {
	return conn.APIError{
		Code: conn.ErrCodeUpgradeRequired, Stage: conn.StageChannel, Message: "Update local netd",
		Upgrade: &proto.Upgrade{
			Target: "localNetd", RequiredVersion: proto.ControlProtocolVersion,
			MissingCapabilities: missing,
		},
	}
}

func (c controlClient) negotiate(ctx context.Context) (string, error) {
	data, id, err := c.request(ctx, http.MethodGet, helloPath, nil, nil, maxControlRespSize)
	if err != nil {
		return "", err
	}
	var hello proto.ControlHello
	if err := json.Unmarshal(data, &hello); err != nil {
		return "", fmt.Errorf("invalid control hello: %w", err)
	}
	if proto.EvaluateHandshake(proto.ControlProtocolHandshake("cli", cliVersion), hello.Protocol) == proto.UpgradeRequired {
		return "", localUpgrade()
	}
	var missing []string
	for _, cap := range proto.ControlCapabilities() {
		if !slices.Contains(hello.Protocol.Capabilities, cap) {
			missing = append(missing, cap)
		}
	}
	if len(missing) > 0 {
		return "", localUpgrade(missing...)
	}
	if id == "" || id != hello.InstanceID {
		return "", errors.New("invalid control hello instance")
	}
	return id, nil
}

// --- node list ---

func runNode(ctx context.Context, args []string, g globalOpts, deps cliDeps) int {
	if len(args) == 0 {
		return writeFailure(deps, g.jsonOut, exitUsage, "unknown_subcommand", "usage: airtty node <list|score> [--on <node|auto>] [--gpu] [--json]")
	}
	if args[0] == "score" {
		return runNodeScore(ctx, args[1:], g, deps)
	}
	if args[0] != "list" {
		return writeFailure(deps, g.jsonOut, exitUsage, "unknown_subcommand", "usage: airtty node <list|score> [--on <node|auto>] [--gpu] [--json]")
	}
	fs := flag.NewFlagSet("node list", flag.ContinueOnError)
	bindCommonFlags(fs, &g)
	if _, err := parseSubFlags("node list", args[1:], fs, map[string]bool{
		"on": true, "control-url": true, "control-sock": true, "control-socket": true, "control-token": true,
	}); err != nil {
		return writeFailure(deps, g.jsonOut, exitUsage, "invalid_flags", err.Error())
	}
	targetNode, err := validateTargetNode(g.targetNode)
	if err != nil {
		return writeFailure(deps, g.jsonOut, exitUsage, "invalid_node", err.Error())
	}

	status, configured, err := controlObject(ctx, g, deps, "/v1/status", nil)
	if err != nil {
		return writeControlFailure(deps, g, err)
	}
	nodes := []map[string]any{}
	if !configured {
		nodes = append(nodes, map[string]any{
			"id":     "local",
			"name":   "This Mac / Local",
			"tier":   "local",
			"online": true,
			"daemon": false,
		})
	} else {
		localID, _ := status["nodeId"].(string)
		if localID == "" {
			localID = "local"
		}
		nodes = append(nodes, map[string]any{
			"id":     localID,
			"name":   status["nodeName"],
			"tier":   "local",
			"online": true,
			"daemon": true,
		})
		if peers, ok := status["peers"].([]any); ok {
			for _, rawPeer := range peers {
				pm, ok := rawPeer.(map[string]any)
				if !ok {
					continue
				}
				nodes = append(nodes, pm)
			}
		}
	}
	if targetNode != "local" && targetNode != "auto" {
		filtered := make([]map[string]any, 0, len(nodes))
		for _, n := range nodes {
			id, _ := n["id"].(string)
			nid, _ := n["nodeId"].(string)
			if id == targetNode || nid == targetNode {
				filtered = append(filtered, n)
			}
		}
		nodes = filtered
	}
	payload := map[string]any{
		"targetNode":      targetNode,
		"daemonConnected": configured,
		"count":           len(nodes),
		"nodes":           nodes,
	}
	var b strings.Builder
	fmt.Fprintf(&b, "daemonConnected=%t count=%d target=%s\n", configured, len(nodes), targetNode)
	for _, n := range nodes {
		id := n["id"]
		if id == nil {
			id = n["nodeId"]
		}
		fmt.Fprintf(&b, "  - %v (tier=%v online=%v)\n", id, n["tier"], n["online"])
	}
	return writeSuccess(deps, g.jsonOut, payload, b.String())
}

// --- term list ---

func runTerm(ctx context.Context, args []string, g globalOpts, deps cliDeps) int {
	if len(args) == 0 || args[0] != "list" {
		return writeFailure(deps, g.jsonOut, exitUsage, "unknown_subcommand", "usage: airtty term list [--on <node|auto>] [--ws <id>] [--json]")
	}
	fs := flag.NewFlagSet("term list", flag.ContinueOnError)
	bindCommonFlags(fs, &g)
	var wsID string
	fs.StringVar(&wsID, "ws", "", "filter by workspace id")
	if _, err := parseSubFlags("term list", args[1:], fs, map[string]bool{
		"on": true, "control-url": true, "control-sock": true, "control-socket": true, "control-token": true,
		"ws": true,
	}); err != nil {
		return writeFailure(deps, g.jsonOut, exitUsage, "invalid_flags", err.Error())
	}
	targetNode, err := validateTargetNode(g.targetNode)
	if err != nil {
		return writeFailure(deps, g.jsonOut, exitUsage, "invalid_node", err.Error())
	}

	query := url.Values{}
	if targetNode != "local" && targetNode != "auto" {
		query.Set("peerNodeId", targetNode)
	}
	raw, configured, err := controlObject(ctx, g, deps, "/v1/conn/pty-sessions", query)
	if err != nil {
		return writeControlFailure(deps, g, err)
	}
	sessions := []map[string]any{}
	arr, _ := raw["sessions"].([]any)
	for _, item := range arr {
		sm, ok := item.(map[string]any)
		if !ok {
			continue
		}
		labels, _ := sm["labels"].(map[string]any)
		if wsID != "" && labels["airtty.workspaceId"] != wsID {
			continue
		}
		sessions = append(sessions, sm)
	}
	payload := map[string]any{
		"targetNode":      targetNode,
		"workspaceId":     wsID,
		"daemonConnected": configured,
		"count":           len(sessions),
		"sessions":        sessions,
	}
	human := fmt.Sprintf("daemonConnected=%t target=%s sessions=%d\n", configured, targetNode, len(sessions))
	return writeSuccess(deps, g.jsonOut, payload, human)
}

// --- sftp status ---

func runSFTP(ctx context.Context, args []string, g globalOpts, deps cliDeps) int {
	if len(args) == 0 || args[0] != "status" {
		return writeFailure(deps, g.jsonOut, exitUsage, "unknown_subcommand", "usage: airtty sftp status [--on <node|auto>] [--json]")
	}
	fs := flag.NewFlagSet("sftp status", flag.ContinueOnError)
	bindCommonFlags(fs, &g)
	if _, err := parseSubFlags("sftp status", args[1:], fs, map[string]bool{
		"on": true, "control-url": true, "control-sock": true, "control-socket": true, "control-token": true,
	}); err != nil {
		return writeFailure(deps, g.jsonOut, exitUsage, "invalid_flags", err.Error())
	}
	targetNode, err := validateTargetNode(g.targetNode)
	if err != nil {
		return writeFailure(deps, g.jsonOut, exitUsage, "invalid_node", err.Error())
	}

	status, configured, err := controlObject(ctx, g, deps, "/v1/status", nil)
	if err != nil {
		return writeControlFailure(deps, g, err)
	}
	daemonState := "offline"
	if configured {
		daemonState = "online"
		if st, ok := status["state"].(string); ok && st != "" {
			daemonState = st
		}
	}
	payload := map[string]any{
		"targetNode":      targetNode,
		"daemonConnected": configured,
		"daemonState":     daemonState,
		"providers":       []string{"local_fs", "ssh_sftp_bulk", "mesh_peer_sftp"},
		"bridgeEndpoints": []string{"/v1/conn/stream/sftp"},
		"resumeSupported": true,
		"stagingPrefix":   ".airtty-up-",
	}
	human := fmt.Sprintf("sftp target=%s daemonConnected=%t state=%s resume=true\n", targetNode, configured, daemonState)
	return writeSuccess(deps, g.jsonOut, payload, human)
}

// --- skills get <topic> ---

func runSkills(args []string, g globalOpts, deps cliDeps) int {
	if len(args) == 0 || args[0] != "get" {
		return writeFailure(deps, g.jsonOut, exitUsage, "unknown_subcommand", "usage: airtty skills get <cli|orchestration> [--full] [--json]")
	}
	fs := flag.NewFlagSet("skills get", flag.ContinueOnError)
	bindCommonFlags(fs, &g)
	var full bool
	fs.BoolVar(&full, "full", false, "include expanded flags and examples")
	pos, err := parseSubFlags("skills get", args[1:], fs, map[string]bool{
		"on": true, "control-url": true, "control-sock": true, "control-socket": true, "control-token": true,
	})
	if err != nil {
		return writeFailure(deps, g.jsonOut, exitUsage, "invalid_flags", err.Error())
	}
	if len(pos) != 1 {
		return writeFailure(deps, g.jsonOut, exitUsage, "missing_topic", "usage: airtty skills get <cli|orchestration> [--full] [--json]")
	}
	topic := strings.ToLower(strings.TrimSpace(pos[0]))
	md, err := renderSkillManual(topic, full)
	if err != nil {
		return writeFailure(deps, g.jsonOut, exitUsage, "unknown_topic", err.Error())
	}
	payload := map[string]any{
		"topic":    topic,
		"format":   "markdown",
		"full":     full,
		"content":  md,
		"commands": cliCommandCatalog(),
	}
	return writeSuccess(deps, g.jsonOut, payload, md)
}

func writeHelp(deps cliDeps, jsonOut bool) int {
	md, _ := renderSkillManual("cli", false)
	payload := map[string]any{
		"name":     proto.BrandSlug,
		"version":  cliVersion,
		"commands": cliCommandCatalog(),
	}
	return writeSuccess(deps, jsonOut, payload, md)
}

func writeSuccess(deps cliDeps, jsonOut bool, data any, human string) int {
	if jsonOut {
		return writeJSONLine(deps.stdout, cliEnvelope{
			OK:              true,
			Data:            data,
			ProtocolVersion: proto.ControlProtocolVersion,
		})
	}
	_, _ = io.WriteString(deps.stdout, human)
	return exitOK
}

func writeFailure(deps cliDeps, jsonOut bool, code int, errCode, msg string) int {
	return writeFailureSecret(deps, jsonOut, code, errCode, msg, "")
}

func writeFailureSecret(deps cliDeps, jsonOut bool, code int, errCode, msg, secret string) int {
	if tok := strings.TrimSpace(secret); tok != "" {
		msg = strings.ReplaceAll(msg, tok, "[REDACTED]")
	}
	cleanMsg := proto.RedactPreview(msg, 400)
	if jsonOut {
		_ = writeJSONLine(deps.stdout, cliEnvelope{
			OK: false,
			Error: &cliError{
				Code:    errCode,
				Message: cleanMsg,
			},
			ProtocolVersion: proto.ControlProtocolVersion,
		})
		return code
	}
	_, _ = fmt.Fprintf(deps.stderr, "error [%s]: %s\n", errCode, cleanMsg)
	return code
}

func writeJSONLine(w io.Writer, env cliEnvelope) int {
	raw, err := json.Marshal(env)
	if err != nil {
		return exitError
	}
	raw = append(raw, '\n')
	if _, err := w.Write(raw); err != nil {
		return exitError
	}
	return exitOK
}
