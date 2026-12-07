package sandbox

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"runtime"
	"strconv"
	"strings"
	"time"
	"unicode/utf8"

	"sshmon/mesh/agent"
	"sshmon/mesh/proto"
)

var (
	ociRepoSegmentRegex = regexp.MustCompile(`^[a-z0-9]+(?:[._-][a-z0-9]+)*$`)
	ociTagRegex         = regexp.MustCompile(`^[A-Za-z0-9_][A-Za-z0-9._-]{0,127}$`)
	ociDigestRegex      = regexp.MustCompile(`^sha256:[a-f0-9]{64}$`)
	ociHostRegex        = regexp.MustCompile(`^[A-Za-z0-9](?:[A-Za-z0-9.-]*[A-Za-z0-9])?(?::[0-9]{1,5})?$`)
)

func hasControlChars(s string) bool {
	if !utf8.ValidString(s) {
		return true
	}
	for _, r := range s {
		if r < 0x20 || r == 0x7f {
			return true
		}
	}
	return false
}

// ValidateWorkspacePath ensures raw is an absolute existing directory with no
// NUL/control bytes, resolves symlinks via filepath.EvalSymlinks, and blocks
// sensitive system roots and credential directories.
func ValidateWorkspacePath(raw string) (string, error) {
	if raw == "" || strings.TrimSpace(raw) == "" {
		return "", fmt.Errorf("%w: workspacePath is required", ErrUnsafeWorkspacePath)
	}
	if len(raw) > MaxWorkspacePathBytes {
		return "", fmt.Errorf("%w: workspacePath exceeds %d bytes", ErrUnsafeWorkspacePath, MaxWorkspacePathBytes)
	}
	if hasControlChars(raw) {
		return "", fmt.Errorf("%w: workspacePath contains control characters or invalid UTF-8", ErrUnsafeWorkspacePath)
	}
	trimmed := strings.TrimSpace(raw)
	if !filepath.IsAbs(trimmed) {
		return "", fmt.Errorf("%w: workspacePath must be absolute", ErrUnsafeWorkspacePath)
	}
	cleaned := filepath.Clean(trimmed)
	if hasUnsafeMountSyntaxChars(cleaned) {
		return "", fmt.Errorf("%w: workspacePath contains forbidden mount syntax character (',', '\"', or ':')", ErrUnsafeWorkspacePath)
	}
	if reason := matchBlockedPathString(cleaned); reason != "" {
		return "", fmt.Errorf("%w: %s", ErrUnsafeWorkspacePath, reason)
	}

	resolved, err := filepath.EvalSymlinks(cleaned)
	if err != nil {
		return "", fmt.Errorf("%w: cannot resolve workspacePath: %v", ErrUnsafeWorkspacePath, err)
	}
	resolvedClean := filepath.Clean(resolved)
	if hasUnsafeMountSyntaxChars(cleaned) || hasUnsafeMountSyntaxChars(resolvedClean) {
		return "", fmt.Errorf("%w: workspacePath contains forbidden mount syntax character (',', '\"', or ':')", ErrUnsafeWorkspacePath)
	}
	if reason := matchBlockedPathString(resolvedClean); reason != "" {
		return "", fmt.Errorf("%w: resolved path blocked (%s)", ErrUnsafeWorkspacePath, reason)
	}

	info, err := os.Stat(resolvedClean)
	if err != nil {
		return "", fmt.Errorf("%w: cannot stat workspacePath: %v", ErrUnsafeWorkspacePath, err)
	}
	if !info.IsDir() {
		return "", fmt.Errorf("%w: workspacePath must be a directory", ErrUnsafeWorkspacePath)
	}
	return resolvedClean, nil
}

func hasUnsafeMountSyntaxChars(p string) bool {
	if strings.ContainsAny(p, `,"`) {
		return true
	}
	if runtime.GOOS != "windows" && strings.ContainsRune(p, ':') {
		return true
	}
	return false
}

func matchBlockedPathString(p string) string {
	slash := filepath.ToSlash(filepath.Clean(strings.TrimSpace(p)))
	lower := strings.ToLower(slash)

	if strings.Contains(lower, "docker.sock") ||
		strings.Contains(lower, "podman.sock") ||
		strings.Contains(lower, "containerd.sock") {
		return "container runtime socket is forbidden"
	}

	// Block filesystem root (Unix `/` or Windows `C:/`).
	if slash == "/" || (len(slash) == 3 && slash[1] == ':' && slash[2] == '/') {
		return "filesystem root is forbidden"
	}

	blockedPrefixes := []string{
		"/etc",
		"/private/etc",
		"/usr",
		"/system",
		"/var/run",
		"/private/var/run",
		"/run",
		"/proc",
		"/sys",
		"/dev",
	}
	for _, pref := range blockedPrefixes {
		if lower == pref || strings.HasPrefix(lower, pref+"/") {
			return fmt.Sprintf("system path %q is forbidden", pref)
		}
	}

	// Block sensitive credential directories for both current user HOME and any user path segment.
	for _, seg := range strings.Split(lower, "/") {
		switch seg {
		case ".ssh", ".aws", ".gnupg":
			return fmt.Sprintf("credential directory %q is forbidden", seg)
		}
	}
	if home, err := os.UserHomeDir(); err == nil && strings.TrimSpace(home) != "" {
		homeSlash := strings.ToLower(filepath.ToSlash(filepath.Clean(home)))
		for _, sub := range []string{".ssh", ".aws", ".gnupg"} {
			target := homeSlash + "/" + sub
			if lower == target || strings.HasPrefix(lower, target+"/") {
				return fmt.Sprintf("home credential directory ~/%s is forbidden", sub)
			}
		}
		if resolvedHome, rerr := filepath.EvalSymlinks(home); rerr == nil {
			rhSlash := strings.ToLower(filepath.ToSlash(filepath.Clean(resolvedHome)))
			for _, sub := range []string{".ssh", ".aws", ".gnupg"} {
				target := rhSlash + "/" + sub
				if lower == target || strings.HasPrefix(lower, target+"/") {
					return fmt.Sprintf("home credential directory ~/%s is forbidden", sub)
				}
			}
		}
	}
	return ""
}

// ValidateDockerImage validates an OCI/Docker image reference strictly and blocks
// leading `-` flag injection, whitespace, control characters, and shell metacharacters.
func ValidateDockerImage(raw string) error {
	s := strings.TrimSpace(raw)
	if s == "" {
		return fmt.Errorf("%w: image is required", ErrInvalidImage)
	}
	if s != raw {
		return fmt.Errorf("%w: image must not have leading or trailing whitespace", ErrInvalidImage)
	}
	if len(s) > MaxImageRefBytes {
		return fmt.Errorf("%w: image exceeds %d bytes", ErrInvalidImage, MaxImageRefBytes)
	}
	if hasControlChars(s) {
		return fmt.Errorf("%w: image contains control characters", ErrInvalidImage)
	}
	if strings.HasPrefix(s, "-") {
		return fmt.Errorf("%w: image must not start with '-' (flag injection blocked)", ErrInvalidImage)
	}
	if strings.ContainsAny(s, " \t\r\n;|&$`<>()'\"\\") {
		return fmt.Errorf("%w: image contains forbidden whitespace or shell characters", ErrInvalidImage)
	}
	if strings.Contains(s, "..") {
		return fmt.Errorf("%w: image must not contain '..'", ErrInvalidImage)
	}

	namePart := s
	if at := strings.IndexByte(namePart, '@'); at >= 0 {
		digest := namePart[at+1:]
		namePart = namePart[:at]
		if !ociDigestRegex.MatchString(digest) {
			return fmt.Errorf("%w: invalid sha256 digest", ErrInvalidImage)
		}
	}

	lastSlash := strings.LastIndexByte(namePart, '/')
	if colon := strings.LastIndexByte(namePart, ':'); colon > lastSlash {
		tag := namePart[colon+1:]
		namePart = namePart[:colon]
		if !ociTagRegex.MatchString(tag) {
			return fmt.Errorf("%w: invalid tag %q", ErrInvalidImage, proto.RedactPreview(tag, 48))
		}
	}

	if namePart == "" {
		return fmt.Errorf("%w: missing repository name", ErrInvalidImage)
	}
	parts := strings.Split(namePart, "/")
	startIdx := 0
	if len(parts) > 1 && (strings.ContainsAny(parts[0], ".:") || parts[0] == "localhost") {
		host := parts[0]
		if !ociHostRegex.MatchString(host) {
			return fmt.Errorf("%w: invalid registry host", ErrInvalidImage)
		}
		if _, portStr, hasPort := strings.Cut(host, ":"); hasPort {
			port, err := strconv.Atoi(portStr)
			if err != nil || port < 1 || port > 65535 {
				return fmt.Errorf("%w: invalid registry port", ErrInvalidImage)
			}
		}
		startIdx = 1
	}
	if startIdx >= len(parts) {
		return fmt.Errorf("%w: missing repository segment", ErrInvalidImage)
	}
	for _, seg := range parts[startIdx:] {
		if !ociRepoSegmentRegex.MatchString(seg) {
			return fmt.Errorf("%w: invalid repository segment %q", ErrInvalidImage, proto.RedactPreview(seg, 48))
		}
	}
	return nil
}

type normalizedResources struct {
	cpus        int
	memoryMiB   int
	pidsLimit   int
	networkMode string
}

func normalizeAndAuditResources(req PlanRequest) (normalizedResources, []GuardrailFinding) {
	var findings []GuardrailFinding
	out := normalizedResources{
		cpus:        req.CPUs,
		memoryMiB:   req.MemoryMiB,
		pidsLimit:   req.PIDsLimit,
		networkMode: strings.ToLower(strings.TrimSpace(req.NetworkMode)),
	}

	if out.cpus == 0 {
		out.cpus = DefaultCPUs
	} else if out.cpus < MinCPUs || out.cpus > MaxCPUs {
		findings = append(findings, GuardrailFinding{
			Severity: SeverityBlock,
			Code:     "cpus_out_of_bounds",
			Message:  fmt.Sprintf("cpus must be between %d and %d (got %d)", MinCPUs, MaxCPUs, out.cpus),
		})
	}

	if out.memoryMiB == 0 {
		out.memoryMiB = DefaultMemoryMiB
	} else if out.memoryMiB < MinMemoryMiB || out.memoryMiB > MaxMemoryMiB {
		findings = append(findings, GuardrailFinding{
			Severity: SeverityBlock,
			Code:     "memory_out_of_bounds",
			Message:  fmt.Sprintf("memoryMiB must be between %d and %d (got %d)", MinMemoryMiB, MaxMemoryMiB, out.memoryMiB),
		})
	}

	if out.pidsLimit == 0 {
		out.pidsLimit = DefaultPIDsLimit
	} else if out.pidsLimit < MinPIDsLimit || out.pidsLimit > MaxPIDsLimit {
		findings = append(findings, GuardrailFinding{
			Severity: SeverityBlock,
			Code:     "pids_out_of_bounds",
			Message:  fmt.Sprintf("pidsLimit must be between %d and %d (got %d)", MinPIDsLimit, MaxPIDsLimit, out.pidsLimit),
		})
	}

	if out.networkMode == "" {
		out.networkMode = "none"
	} else if out.networkMode != "none" && out.networkMode != "bridge" {
		findings = append(findings, GuardrailFinding{
			Severity: SeverityBlock,
			Code:     "invalid_network_mode",
			Message:  fmt.Sprintf("networkMode %q is not allowed (permitted: none, bridge)", proto.RedactPreview(out.networkMode, 32)),
		})
	}

	return out, findings
}

func hasBlockFinding(findings []GuardrailFinding) bool {
	for _, f := range findings {
		if f.Severity == SeverityBlock {
			return true
		}
	}
	return false
}

// DockerBackend plans hardened, unprivileged Docker sandbox runs without mutating host networking.
type DockerBackend struct{}

// Probe discovers docker CLI availability using runner.
func (DockerBackend) Probe(ctx context.Context, runner agent.CommandRunner) BackendStatus {
	if runner == nil {
		runner = agent.ExecRunner{}
	}
	st := BackendStatus{
		Kind:        BackendDocker,
		DisplayName: "Docker (Hardened)",
	}
	bin, err := runner.LookPath("docker")
	if err != nil || strings.TrimSpace(bin) == "" {
		st.Reason = "docker binary not found on PATH"
		return st
	}
	st.BinaryPath = bin
	stdout, stderr, runErr := runner.Run(ctx, bin, "version", "--format", "{{.Client.Version}}")
	ver := strings.TrimSpace(string(stdout))
	if runErr != nil || ver == "" {
		if s2, _, err2 := runner.Run(ctx, bin, "--version"); err2 == nil {
			ver = strings.TrimSpace(string(s2))
			runErr = nil
		} else if ver == "" {
			ver = strings.TrimSpace(string(stderr))
		}
	}
	if runErr != nil {
		st.Reason = proto.RedactPreview(fmt.Sprintf("docker probe failed: %v", runErr), 200)
		return st
	}
	firstLine, _, _ := strings.Cut(ver, "\n")
	st.Version = proto.RedactPreview(strings.TrimSpace(firstLine), 64)
	st.Available = true
	st.Reason = "ready (opt-in hardened plan; zero host proxy/network mutation)"
	return st
}

// Plan validates req and generates hardened `docker run` arguments when allowed.
func (DockerBackend) Plan(req PlanRequest) PlanReport {
	report := PlanReport{
		Backend:        BackendDocker,
		Allowed:        false,
		Image:          strings.TrimSpace(req.Image),
		WorkspacePath:  strings.TrimSpace(req.WorkspacePath),
		WorkspaceMount: DefaultMountTarget,
		HardenedArgs:   []string{},
		Findings:       []GuardrailFinding{},
	}

	resolvedWS, wsErr := ValidateWorkspacePath(req.WorkspacePath)
	if wsErr != nil {
		report.Findings = append(report.Findings, GuardrailFinding{
			Severity: SeverityBlock,
			Code:     "unsafe_workspace_path",
			Message:  proto.RedactPreview(wsErr.Error(), 240),
		})
	} else {
		report.WorkspacePath = resolvedWS
		if hasUnsafeMountSyntaxChars(resolvedWS) {
			report.Findings = append(report.Findings, GuardrailFinding{
				Severity: SeverityBlock,
				Code:     "workspace_path_mount_chars",
				Message:  "workspacePath contains forbidden mount syntax characters",
			})
		}
	}

	if err := ValidateDockerImage(req.Image); err != nil {
		report.Findings = append(report.Findings, GuardrailFinding{
			Severity: SeverityBlock,
			Code:     "invalid_image",
			Message:  proto.RedactPreview(err.Error(), 200),
		})
	}

	res, resFindings := normalizeAndAuditResources(req)
	report.Findings = append(report.Findings, resFindings...)

	if hasBlockFinding(report.Findings) {
		return report
	}

	report.HardenedArgs = buildHardenedDockerArgs(resolvedWS, report.WorkspaceMount, report.Image, res, req.ReadOnlyRoot)
	report.Allowed = true
	report.Findings = append(report.Findings, GuardrailFinding{
		Severity: SeverityInfo,
		Code:     "hardened_defaults_applied",
		Message:  fmt.Sprintf("applied --cap-drop=ALL, no-new-privileges, pids=%d, mem=%dMiB, cpus=%d, network=%s", res.pidsLimit, res.memoryMiB, res.cpus, res.networkMode),
	})
	return report
}

func buildHardenedDockerArgs(hostPath, containerMount, image string, res normalizedResources, readOnlyRoot bool) []string {
	args := []string{
		"run",
		"--rm",
		"-it",
		"--label", "airtty.sandbox=true",
		"--cap-drop=ALL",
		"--security-opt=no-new-privileges",
		fmt.Sprintf("--pids-limit=%d", res.pidsLimit),
		fmt.Sprintf("--memory=%dm", res.memoryMiB),
		fmt.Sprintf("--cpus=%d", res.cpus),
		fmt.Sprintf("--network=%s", res.networkMode),
	}
	if readOnlyRoot {
		args = append(args, "--read-only")
	}
	args = append(args,
		"--mount", fmt.Sprintf("type=bind,src=%s,dst=%s", hostPath, containerMount),
		"--workdir", containerMount,
		image,
	)
	return args
}

type dockerPSLine struct {
	ID        string `json:"ID"`
	Names     string `json:"Names"`
	Image     string `json:"Image"`
	Status    string `json:"Status"`
	Labels    string `json:"Labels"`
	CreatedAt string `json:"CreatedAt"`
}

// ListInstances queries Docker containers labeled `airtty.sandbox=true` using runner.
func (DockerBackend) ListInstances(ctx context.Context, runner agent.CommandRunner) ([]InstanceInfo, error) {
	if runner == nil {
		runner = agent.ExecRunner{}
	}
	bin, err := runner.LookPath("docker")
	if err != nil || strings.TrimSpace(bin) == "" {
		return []InstanceInfo{}, nil
	}
	stdout, stderr, runErr := runner.Run(ctx, bin, "ps", "-a", "--filter", "label=airtty.sandbox=true", "--format", "{{json .}}")
	if runErr != nil {
		msg := strings.TrimSpace(string(stderr))
		if msg == "" {
			msg = runErr.Error()
		}
		return []InstanceInfo{}, fmt.Errorf("docker ps failed: %s", proto.RedactPreview(msg, 180))
	}
	const maxOutputBytes = 1 << 20
	if len(stdout) > maxOutputBytes {
		stdout = stdout[:maxOutputBytes]
	}
	out := []InstanceInfo{}
	for _, rawLine := range strings.Split(string(stdout), "\n") {
		line := strings.TrimSpace(rawLine)
		if line == "" {
			continue
		}
		var rec dockerPSLine
		if err := json.Unmarshal([]byte(line), &rec); err != nil {
			continue
		}
		wsPath := ""
		for _, kv := range strings.Split(rec.Labels, ",") {
			k, v, ok := strings.Cut(kv, "=")
			if ok && strings.TrimSpace(k) == "airtty.workspace" {
				wsPath = proto.RedactPreview(strings.TrimSpace(v), 256)
			}
		}
		createdMs := parseDockerCreatedMs(rec.CreatedAt)
		out = append(out, InstanceInfo{
			ID:              proto.RedactPreview(strings.TrimSpace(rec.ID), 64),
			Backend:         BackendDocker,
			Name:            proto.RedactPreview(strings.TrimSpace(rec.Names), 128),
			Image:           proto.RedactPreview(strings.TrimSpace(rec.Image), 128),
			WorkspacePath:   wsPath,
			Status:          proto.RedactPreview(strings.TrimSpace(rec.Status), 64),
			CreatedAtUnixMs: createdMs,
		})
	}
	return out, nil
}

func parseDockerCreatedMs(raw string) int64 {
	s := strings.TrimSpace(raw)
	if s == "" {
		return 0
	}
	for _, layout := range []string{
		time.RFC3339,
		"2006-01-02 15:04:05 -0700 MST",
		"2006-01-02 15:04:05 -0700",
	} {
		if t, err := time.Parse(layout, s); err == nil {
			return t.UTC().UnixMilli()
		}
	}
	return 0
}

// DevcontainerBackend plans hardened container runs audited against devcontainer.json.
type DevcontainerBackend struct{}

// Probe reports devcontainer + docker readiness without mutating the host.
func (DevcontainerBackend) Probe(ctx context.Context, runner agent.CommandRunner) BackendStatus {
	if runner == nil {
		runner = agent.ExecRunner{}
	}
	dockerStatus := (DockerBackend{}).Probe(ctx, runner)
	st := BackendStatus{
		Kind:        BackendDevcontainer,
		DisplayName: "Devcontainer (Audited)",
	}
	if bin, err := runner.LookPath("devcontainer"); err == nil && strings.TrimSpace(bin) != "" {
		st.BinaryPath = bin
		if out, _, rerr := runner.Run(ctx, bin, "--version"); rerr == nil {
			first, _, _ := strings.Cut(strings.TrimSpace(string(out)), "\n")
			st.Version = proto.RedactPreview(strings.TrimSpace(first), 64)
		}
	} else if dockerStatus.Available {
		st.BinaryPath = dockerStatus.BinaryPath
		st.Version = dockerStatus.Version
	}
	if !dockerStatus.Available {
		st.Reason = "requires docker runtime (" + dockerStatus.Reason + ")"
		return st
	}
	st.Available = true
	st.Reason = "ready (JSONC audited with O_NOFOLLOW; dangerous flags blocked)"
	return st
}

// Plan loads and audits devcontainer.json and merges hardened Docker defaults.
func (DevcontainerBackend) Plan(req PlanRequest) PlanReport {
	report := PlanReport{
		Backend:        BackendDevcontainer,
		Allowed:        false,
		Image:          req.Image,
		WorkspacePath:  strings.TrimSpace(req.WorkspacePath),
		WorkspaceMount: DefaultMountTarget,
		HardenedArgs:   []string{},
		Findings:       []GuardrailFinding{},
	}

	resolvedWS, wsErr := ValidateWorkspacePath(req.WorkspacePath)
	if wsErr != nil {
		report.Findings = append(report.Findings, GuardrailFinding{
			Severity: SeverityBlock,
			Code:     "unsafe_workspace_path",
			Message:  proto.RedactPreview(wsErr.Error(), 240),
		})
		return report
	}
	report.WorkspacePath = resolvedWS
	if hasUnsafeMountSyntaxChars(resolvedWS) {
		report.Findings = append(report.Findings, GuardrailFinding{
			Severity: SeverityBlock,
			Code:     "workspace_path_mount_chars",
			Message:  "workspacePath contains forbidden mount syntax characters",
		})
	}

	summary, dcFindings, dcErr := LoadDevcontainer(resolvedWS)
	report.Devcontainer = summary
	report.Findings = append(report.Findings, dcFindings...)
	if dcErr != nil {
		if errors.Is(dcErr, os.ErrNotExist) {
			report.Findings = append(report.Findings, GuardrailFinding{
				Severity: SeverityBlock,
				Code:     "devcontainer_not_found",
				Message:  "no .devcontainer/devcontainer.json or .devcontainer.json found in workspace",
			})
		} else if !hasBlockFinding(report.Findings) {
			report.Findings = append(report.Findings, GuardrailFinding{
				Severity: SeverityBlock,
				Code:     "devcontainer_load_failed",
				Message:  proto.RedactPreview(dcErr.Error(), 200),
			})
		}
	}

	rawImage := req.Image
	if summary != nil {
		if summary.WorkspaceFolder != "" {
			report.WorkspaceMount = summary.WorkspaceFolder
		}
		if rawImage == "" && summary.Image != "" {
			rawImage = summary.Image
		}
	}
	report.Image = strings.TrimSpace(rawImage)
	if err := ValidateDockerImage(rawImage); err != nil {
		// Avoid duplicate image error if devcontainer audit already reported it for doc.Image.
		already := false
		if req.Image == "" {
			for _, f := range report.Findings {
				if f.Code == "devcontainer_invalid_image" {
					already = true
					break
				}
			}
		}
		if !already {
			report.Findings = append(report.Findings, GuardrailFinding{
				Severity: SeverityBlock,
				Code:     "invalid_image",
				Message:  proto.RedactPreview(err.Error(), 200),
			})
		}
	}

	res, resFindings := normalizeAndAuditResources(req)
	report.Findings = append(report.Findings, resFindings...)
	if hasBlockFinding(report.Findings) {
		return report
	}

	report.HardenedArgs = buildHardenedDockerArgs(resolvedWS, report.WorkspaceMount, report.Image, res, req.ReadOnlyRoot)
	report.Allowed = true
	report.Findings = append(report.Findings, GuardrailFinding{
		Severity: SeverityInfo,
		Code:     "devcontainer_audited",
		Message:  fmt.Sprintf("devcontainer passed audit (envKeys=%d, values omitted)", len(summary.EnvKeys)),
	})
	return report
}

// AppleVZPlanner provides descriptor & bounds validation for macOS Virtualization.framework
// without spawning subprocesses or crashing on unsupported hosts.
type AppleVZPlanner struct{}

// Probe cleanly reports Apple Virtualization.framework as unavailable in this build.
func (AppleVZPlanner) Probe(_ context.Context, _ agent.CommandRunner) BackendStatus {
	reason := "Apple Virtualization.framework is only supported on macOS"
	if runtime.GOOS == "darwin" {
		reason = "Apple Virtualization.framework VM runtime requires com.apple.security.virtualization entitlement (unavailable in CLI/netd planner)"
	}
	return BackendStatus{
		Kind:        BackendAppleVZ,
		DisplayName: "Apple Virtualization.framework",
		Available:   false,
		BinaryPath:  "",
		Version:     "",
		Reason:      reason,
	}
}

// Plan validates workspace path and resource bounds for an Apple VZ guest plan and
// cleanly marks allowed=false because the VM runtime is unavailable.
func (AppleVZPlanner) Plan(req PlanRequest) PlanReport {
	report := PlanReport{
		Backend:        BackendAppleVZ,
		Allowed:        false,
		Image:          strings.TrimSpace(req.Image),
		WorkspacePath:  strings.TrimSpace(req.WorkspacePath),
		WorkspaceMount: DefaultMountTarget,
		HardenedArgs:   []string{},
		Findings:       []GuardrailFinding{},
	}
	if resolvedWS, err := ValidateWorkspacePath(req.WorkspacePath); err != nil {
		report.Findings = append(report.Findings, GuardrailFinding{
			Severity: SeverityBlock,
			Code:     "unsafe_workspace_path",
			Message:  proto.RedactPreview(err.Error(), 240),
		})
	} else {
		report.WorkspacePath = resolvedWS
	}
	if report.Image != "" {
		if err := ValidateDockerImage(report.Image); err != nil {
			report.Findings = append(report.Findings, GuardrailFinding{
				Severity: SeverityBlock,
				Code:     "invalid_image",
				Message:  proto.RedactPreview(err.Error(), 200),
			})
		}
	}
	_, resFindings := normalizeAndAuditResources(req)
	report.Findings = append(report.Findings, resFindings...)
	report.Findings = append(report.Findings, GuardrailFinding{
		Severity: SeverityBlock,
		Code:     "backend_unavailable",
		Message:  (AppleVZPlanner{}).Probe(context.Background(), nil).Reason,
	})
	return report
}

// ProbeBackends returns status descriptors for all three sandbox backends in deterministic order.
func ProbeBackends(ctx context.Context, runner agent.CommandRunner) []BackendStatus {
	if ctx == nil {
		ctx = context.Background()
	}
	if runner == nil {
		runner = agent.ExecRunner{}
	}
	return []BackendStatus{
		(DockerBackend{}).Probe(ctx, runner),
		(DevcontainerBackend{}).Probe(ctx, runner),
		(AppleVZPlanner{}).Probe(ctx, runner),
	}
}

// UnavailableBackends returns read-only unavailable descriptors without touching PATH
// or spawning subprocesses (used in SandboxInProcess / MAS mode).
func UnavailableBackends(reason string) []BackendStatus {
	clean := proto.RedactPreview(strings.TrimSpace(reason), 200)
	if clean == "" {
		clean = "sandbox backend probing disabled in sandbox mode"
	}
	return []BackendStatus{
		{Kind: BackendDocker, DisplayName: "Docker (Hardened)", Available: false, Reason: clean},
		{Kind: BackendDevcontainer, DisplayName: "Devcontainer (Audited)", Available: false, Reason: clean},
		{Kind: BackendAppleVZ, DisplayName: "Apple Virtualization.framework", Available: false, Reason: clean},
	}
}

// Plan dispatches req to the corresponding backend planner.
func Plan(req PlanRequest) (PlanReport, error) {
	switch req.Backend {
	case BackendDocker:
		return (DockerBackend{}).Plan(req), nil
	case BackendDevcontainer:
		return (DevcontainerBackend{}).Plan(req), nil
	case BackendAppleVZ:
		return (AppleVZPlanner{}).Plan(req), nil
	default:
		return PlanReport{}, fmt.Errorf("%w: %q", ErrUnsupportedBackend, proto.RedactPreview(string(req.Backend), 32))
	}
}

// ListInstances returns known AirTTY-labeled sandbox instances across available backends.
func ListInstances(ctx context.Context, runner agent.CommandRunner) ([]InstanceInfo, error) {
	if ctx == nil {
		ctx = context.Background()
	}
	return (DockerBackend{}).ListInstances(ctx, runner)
}
