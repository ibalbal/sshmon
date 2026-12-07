package sandbox

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"unicode/utf8"

	"sshmon/mesh/proto"
)

// StripJSONC removes `//` line comments, `/* ... */` block comments, and trailing
// commas before `}` or `]` while leaving string literals untouched.
func StripJSONC(src []byte) ([]byte, error) {
	if !utf8.Valid(src) {
		return nil, fmt.Errorf("%w: invalid UTF-8 encoding", ErrInvalidDevcontainer)
	}
	// Pass 1: strip // and /* */ comments while preserving string literals and newlines.
	noComments := make([]byte, 0, len(src))
	inString := false
	escaped := false
	for i := 0; i < len(src); i++ {
		c := src[i]
		if inString {
			noComments = append(noComments, c)
			if escaped {
				escaped = false
			} else if c == '\\' {
				escaped = true
			} else if c == '"' {
				inString = false
			}
			continue
		}
		if c == '"' {
			inString = true
			noComments = append(noComments, c)
			continue
		}
		if c == '/' && i+1 < len(src) {
			next := src[i+1]
			if next == '/' {
				i += 2
				for i < len(src) && src[i] != '\n' {
					i++
				}
				if i < len(src) && src[i] == '\n' {
					noComments = append(noComments, '\n')
				}
				continue
			}
			if next == '*' {
				i += 2
				closed := false
				for i+1 < len(src) {
					if src[i] == '*' && src[i+1] == '/' {
						i++
						closed = true
						break
					}
					if src[i] == '\n' {
						noComments = append(noComments, '\n')
					}
					i++
				}
				if !closed {
					return nil, fmt.Errorf("%w: unterminated block comment", ErrInvalidDevcontainer)
				}
				continue
			}
		}
		noComments = append(noComments, c)
	}
	if inString {
		return nil, fmt.Errorf("%w: unterminated string literal", ErrInvalidDevcontainer)
	}

	// Pass 2: strip trailing commas immediately before `}` or `]` (ignoring whitespace).
	out := make([]byte, 0, len(noComments))
	inString = false
	escaped = false
	for i := 0; i < len(noComments); i++ {
		c := noComments[i]
		if inString {
			out = append(out, c)
			if escaped {
				escaped = false
			} else if c == '\\' {
				escaped = true
			} else if c == '"' {
				inString = false
			}
			continue
		}
		if c == '"' {
			inString = true
			out = append(out, c)
			continue
		}
		if c == ',' {
			j := i + 1
			for j < len(noComments) && isJSONWhitespace(noComments[j]) {
				j++
			}
			if j < len(noComments) && (noComments[j] == '}' || noComments[j] == ']') {
				continue
			}
		}
		out = append(out, c)
	}
	return out, nil
}

func isJSONWhitespace(b byte) bool {
	return b == ' ' || b == '\t' || b == '\r' || b == '\n'
}

type rawDevcontainerFile struct {
	Name              string                     `json:"name"`
	Image             string                     `json:"image"`
	WorkspaceFolder   string                     `json:"workspaceFolder"`
	RemoteUser        string                     `json:"remoteUser"`
	ForwardPorts      []json.RawMessage          `json:"forwardPorts"`
	ContainerEnv      map[string]json.RawMessage `json:"containerEnv"`
	RemoteEnv         map[string]json.RawMessage `json:"remoteEnv"`
	Privileged        bool                       `json:"privileged"`
	CapAdd            []string                   `json:"capAdd"`
	SecurityOpt       []string                   `json:"securityOpt"`
	RunArgs           []string                   `json:"runArgs"`
	Mounts            []json.RawMessage          `json:"mounts"`
	InitializeCommand json.RawMessage            `json:"initializeCommand"`
	PostCreateCommand json.RawMessage            `json:"postCreateCommand"`
	PostStartCommand  json.RawMessage            `json:"postStartCommand"`
}

type rawMountObject struct {
	Source string `json:"source"`
	Src    string `json:"src"`
	Target string `json:"target"`
	Type   string `json:"type"`
}

var blockedCapabilities = map[string]bool{
	"ALL":             true,
	"SYS_ADMIN":       true,
	"NET_ADMIN":       true,
	"SYS_PTRACE":      true,
	"SYS_MODULE":      true,
	"SYS_RAWIO":       true,
	"DAC_READ_SEARCH": true,
}

// LoadDevcontainer locates, securely opens (O_NOFOLLOW, <= 256 KiB), strips JSONC,
// parses, and audits `.devcontainer/devcontainer.json` or `.devcontainer.json`
// under workspacePath. Environment variable values are strictly discarded.
func LoadDevcontainer(workspacePath string) (*DevcontainerSummary, []GuardrailFinding, error) {
	resolvedWS, err := ValidateWorkspacePath(workspacePath)
	if err != nil {
		return nil, nil, err
	}

	var targetPath string
	dcDir := filepath.Join(resolvedWS, ".devcontainer")
	if linfo, lerr := os.Lstat(dcDir); lerr == nil {
		if linfo.Mode()&os.ModeSymlink != 0 {
			return nil, []GuardrailFinding{{
				Severity: SeverityBlock,
				Code:     "devcontainer_symlink_forbidden",
				Message:  ".devcontainer directory must not be a symlink",
			}}, fmt.Errorf("%w: .devcontainer", ErrSymlinkForbidden)
		}
		if linfo.IsDir() {
			cand := filepath.Join(dcDir, "devcontainer.json")
			if _, serr := os.Lstat(cand); serr == nil {
				targetPath = cand
			}
		}
	}
	if targetPath == "" {
		cand := filepath.Join(resolvedWS, ".devcontainer.json")
		if _, serr := os.Lstat(cand); serr == nil {
			targetPath = cand
		}
	}
	if targetPath == "" {
		return nil, nil, os.ErrNotExist
	}

	f, info, err := openRegularNoFollow(targetPath)
	if err != nil {
		if errors.Is(err, ErrSymlinkForbidden) {
			return nil, []GuardrailFinding{{
				Severity: SeverityBlock,
				Code:     "devcontainer_symlink_forbidden",
				Message:  "devcontainer.json must not be a symlink",
			}}, err
		}
		return nil, nil, err
	}
	defer f.Close()

	if info.Size() > MaxDevcontainerBytes {
		return nil, []GuardrailFinding{{
			Severity: SeverityBlock,
			Code:     "devcontainer_too_large",
			Message:  fmt.Sprintf("devcontainer.json exceeds %d byte cap", MaxDevcontainerBytes),
		}}, ErrDevcontainerTooBig
	}

	raw, err := io.ReadAll(io.LimitReader(f, MaxDevcontainerBytes+1))
	if err != nil {
		return nil, nil, err
	}
	if len(raw) > MaxDevcontainerBytes {
		return nil, []GuardrailFinding{{
			Severity: SeverityBlock,
			Code:     "devcontainer_too_large",
			Message:  fmt.Sprintf("devcontainer.json exceeds %d byte cap", MaxDevcontainerBytes),
		}}, ErrDevcontainerTooBig
	}

	return ParseAndAuditDevcontainerJSONC(raw)
}

// ParseAndAuditDevcontainerJSONC strips JSONC comments/trailing commas and audits
// the parsed devcontainer document, returning only sanitized metadata (env key names only).
func ParseAndAuditDevcontainerJSONC(raw []byte) (*DevcontainerSummary, []GuardrailFinding, error) {
	if len(raw) > MaxDevcontainerBytes {
		return nil, []GuardrailFinding{{
			Severity: SeverityBlock,
			Code:     "devcontainer_too_large",
			Message:  fmt.Sprintf("devcontainer.json exceeds %d byte cap", MaxDevcontainerBytes),
		}}, ErrDevcontainerTooBig
	}
	cleaned, err := StripJSONC(raw)
	if err != nil {
		return nil, []GuardrailFinding{{
			Severity: SeverityBlock,
			Code:     "devcontainer_invalid_jsonc",
			Message:  proto.RedactPreview(err.Error(), 200),
		}}, err
	}
	trimmed := bytes.TrimSpace(cleaned)
	if len(trimmed) == 0 || trimmed[0] != '{' {
		return nil, []GuardrailFinding{{
			Severity: SeverityBlock,
			Code:     "devcontainer_invalid_json",
			Message:  "devcontainer.json must contain a JSON object",
		}}, fmt.Errorf("%w: expected JSON object", ErrInvalidDevcontainer)
	}

	var doc rawDevcontainerFile
	dec := json.NewDecoder(bytes.NewReader(trimmed))
	if err := dec.Decode(&doc); err != nil {
		return nil, []GuardrailFinding{{
			Severity: SeverityBlock,
			Code:     "devcontainer_invalid_json",
			Message:  proto.RedactPreview(err.Error(), 200),
		}}, fmt.Errorf("%w: %v", ErrInvalidDevcontainer, err)
	}
	var trailing any
	if err := dec.Decode(&trailing); !errors.Is(err, io.EOF) {
		return nil, []GuardrailFinding{{
			Severity: SeverityBlock,
			Code:     "devcontainer_trailing_tokens",
			Message:  "unexpected trailing data in devcontainer.json",
		}}, fmt.Errorf("%w: trailing tokens", ErrInvalidDevcontainer)
	}

	findings := make([]GuardrailFinding, 0)

	// Extract sorted unique env key names ONLY — explicitly discard all values
	// and strip any embedded '=...' suffix if a malformed key embeds a value.
	keySet := make(map[string]struct{}, len(doc.ContainerEnv)+len(doc.RemoteEnv))
	addEnvKey := func(rawKey string) {
		name, _, _ := strings.Cut(strings.TrimSpace(rawKey), "=")
		if ck := sanitizeMetaString(name, 128); ck != "" {
			keySet[ck] = struct{}{}
		}
	}
	for k := range doc.ContainerEnv {
		addEnvKey(k)
	}
	for k := range doc.RemoteEnv {
		addEnvKey(k)
	}
	envKeys := make([]string, 0, len(keySet))
	for k := range keySet {
		envKeys = append(envKeys, k)
	}
	sort.Strings(envKeys)

	// Extract bounded valid forwardPorts.
	portSet := make(map[int]struct{}, len(doc.ForwardPorts))
	for _, rawPort := range doc.ForwardPorts {
		pt := bytes.TrimSpace(rawPort)
		if len(pt) == 0 {
			continue
		}
		var port int
		var perr error
		if pt[0] == '"' {
			var s string
			if perr = json.Unmarshal(pt, &s); perr == nil {
				port, perr = strconv.Atoi(strings.TrimSpace(s))
			}
		} else {
			perr = json.Unmarshal(pt, &port)
		}
		if perr != nil || port < 1 || port > 65535 {
			findings = append(findings, GuardrailFinding{
				Severity: SeverityWarn,
				Code:     "devcontainer_invalid_port",
				Message:  "ignored out-of-range or non-numeric forwardPorts entry",
			})
			continue
		}
		portSet[port] = struct{}{}
	}
	ports := make([]int, 0, len(portSet))
	for p := range portSet {
		ports = append(ports, p)
	}
	sort.Ints(ports)

	summary := &DevcontainerSummary{
		Name:            sanitizeMetaString(doc.Name, 128),
		Image:           strings.TrimSpace(doc.Image),
		WorkspaceFolder: sanitizeContainerFolder(doc.WorkspaceFolder),
		RemoteUser:      sanitizeMetaString(doc.RemoteUser, 64),
		ForwardPorts:    ports,
		EnvKeys:         envKeys,
	}

	if summary.Image != "" {
		if err := ValidateDockerImage(summary.Image); err != nil {
			findings = append(findings, GuardrailFinding{
				Severity: SeverityBlock,
				Code:     "devcontainer_invalid_image",
				Message:  proto.RedactPreview(err.Error(), 200),
			})
		}
	}

	if doc.Privileged {
		findings = append(findings, GuardrailFinding{
			Severity: SeverityBlock,
			Code:     "devcontainer_privileged",
			Message:  "devcontainer sets privileged: true (hard blocked)",
		})
	}
	for _, capName := range doc.CapAdd {
		if isBlockedCapability(capName) {
			findings = append(findings, GuardrailFinding{
				Severity: SeverityBlock,
				Code:     "devcontainer_dangerous_cap",
				Message:  fmt.Sprintf("capAdd %q is blocked by sandbox hardening policy", sanitizeMetaString(capName, 48)),
			})
		}
	}
	for _, opt := range doc.SecurityOpt {
		if isBlockedSecurityOpt(opt) {
			findings = append(findings, GuardrailFinding{
				Severity: SeverityBlock,
				Code:     "devcontainer_insecure_secopt",
				Message:  fmt.Sprintf("securityOpt %q weakens container confinement (hard blocked)", sanitizeMetaString(opt, 64)),
			})
		}
	}

	findings = append(findings, auditRunArgs(doc.RunArgs)...)
	findings = append(findings, auditDevcontainerMounts(doc.Mounts)...)

	for _, lc := range []struct {
		name string
		raw  json.RawMessage
	}{
		{"initializeCommand", doc.InitializeCommand},
		{"postCreateCommand", doc.PostCreateCommand},
		{"postStartCommand", doc.PostStartCommand},
	} {
		t := bytes.TrimSpace(lc.raw)
		if len(t) > 0 && !bytes.Equal(t, []byte("null")) && !bytes.Equal(t, []byte(`""`)) {
			findings = append(findings, GuardrailFinding{
				Severity: SeverityWarn,
				Code:     "devcontainer_lifecycle_command",
				Message:  fmt.Sprintf("%s is declared and not auto-executed by AirTTY planner", lc.name),
			})
		}
	}

	return summary, findings, nil
}

func auditRunArgs(args []string) []GuardrailFinding {
	var findings []GuardrailFinding
	for i := 0; i < len(args); i++ {
		raw := strings.TrimSpace(args[i])
		if raw == "" {
			continue
		}
		if hasControlChars(raw) {
			findings = append(findings, GuardrailFinding{
				Severity: SeverityBlock,
				Code:     "devcontainer_runarg_control_char",
				Message:  "runArgs contains control characters (hard blocked)",
			})
			continue
		}
		lower := strings.ToLower(raw)

		if lower == "--privileged" || lower == "--privileged=true" || lower == "--privileged=1" {
			findings = append(findings, GuardrailFinding{
				Severity: SeverityBlock,
				Code:     "devcontainer_privileged",
				Message:  "runArgs includes --privileged (hard blocked)",
			})
			continue
		}

		// Split flag=value or consume next arg when value is separate.
		flagName, flagVal, hasEq := strings.Cut(lower, "=")
		origVal := ""
		if hasEq {
			_, origVal, _ = strings.Cut(raw, "=")
		}
		nextVal := func() (string, string) {
			if hasEq {
				return flagVal, origVal
			}
			if i+1 < len(args) {
				i++
				v := strings.TrimSpace(args[i])
				return strings.ToLower(v), v
			}
			return "", ""
		}

		switch flagName {
		case "--pid":
			lv, _ := nextVal()
			if lv == "host" {
				findings = append(findings, GuardrailFinding{
					Severity: SeverityBlock,
					Code:     "devcontainer_host_pid",
					Message:  "runArgs includes --pid=host (hard blocked)",
				})
			}
		case "--network", "--net":
			lv, _ := nextVal()
			if lv == "host" {
				findings = append(findings, GuardrailFinding{
					Severity: SeverityBlock,
					Code:     "devcontainer_host_network",
					Message:  "runArgs includes --network=host (hard blocked; violates N10 isolation)",
				})
			}
		case "--ipc":
			lv, _ := nextVal()
			if lv == "host" {
				findings = append(findings, GuardrailFinding{
					Severity: SeverityBlock,
					Code:     "devcontainer_host_ipc",
					Message:  "runArgs includes --ipc=host (hard blocked)",
				})
			}
		case "--uts", "--userns":
			lv, _ := nextVal()
			if lv == "host" {
				findings = append(findings, GuardrailFinding{
					Severity: SeverityBlock,
					Code:     "devcontainer_host_namespace",
					Message:  fmt.Sprintf("runArgs includes %s=host (hard blocked)", flagName),
				})
			}
		case "--cap-add":
			_, ov := nextVal()
			if isBlockedCapability(ov) {
				findings = append(findings, GuardrailFinding{
					Severity: SeverityBlock,
					Code:     "devcontainer_dangerous_cap",
					Message:  fmt.Sprintf("runArgs --cap-add=%s is blocked", sanitizeMetaString(ov, 48)),
				})
			}
		case "--security-opt":
			_, ov := nextVal()
			if isBlockedSecurityOpt(ov) {
				findings = append(findings, GuardrailFinding{
					Severity: SeverityBlock,
					Code:     "devcontainer_insecure_secopt",
					Message:  fmt.Sprintf("runArgs --security-opt=%s is blocked", sanitizeMetaString(ov, 64)),
				})
			}
		case "--device":
			_, _ = nextVal()
			findings = append(findings, GuardrailFinding{
				Severity: SeverityBlock,
				Code:     "devcontainer_host_device",
				Message:  "runArgs --device host device passthrough is blocked",
			})
		case "-v", "--volume":
			_, ov := nextVal()
			src, _, _ := strings.Cut(ov, ":")
			findings = append(findings, auditMountSource(src, "runArgs volume")...)
		case "--mount":
			_, ov := nextVal()
			findings = append(findings, auditMountSpecString(ov, "runArgs mount")...)
		default:
			// Also catch concatenated -v/var/run/docker.sock:...
			if strings.HasPrefix(raw, "-v/") {
				src, _, _ := strings.Cut(raw[2:], ":")
				findings = append(findings, auditMountSource(src, "runArgs volume")...)
			}
		}
	}
	return findings
}

func auditDevcontainerMounts(mounts []json.RawMessage) []GuardrailFinding {
	var findings []GuardrailFinding
	for _, m := range mounts {
		mt := bytes.TrimSpace(m)
		if len(mt) == 0 || bytes.Equal(mt, []byte("null")) {
			continue
		}
		if mt[0] == '"' {
			var spec string
			if err := json.Unmarshal(mt, &spec); err != nil {
				findings = append(findings, GuardrailFinding{
					Severity: SeverityBlock,
					Code:     "devcontainer_invalid_mount",
					Message:  "malformed string entry in mounts",
				})
				continue
			}
			findings = append(findings, auditMountSpecString(spec, "mounts")...)
			continue
		}
		if mt[0] == '{' {
			var obj rawMountObject
			if err := json.Unmarshal(mt, &obj); err != nil {
				findings = append(findings, GuardrailFinding{
					Severity: SeverityBlock,
					Code:     "devcontainer_invalid_mount",
					Message:  "malformed object entry in mounts",
				})
				continue
			}
			src := strings.TrimSpace(obj.Source)
			if src == "" {
				src = strings.TrimSpace(obj.Src)
			}
			findings = append(findings, auditMountSource(src, "mounts")...)
			continue
		}
		findings = append(findings, GuardrailFinding{
			Severity: SeverityBlock,
			Code:     "devcontainer_invalid_mount",
			Message:  "unsupported entry type in mounts",
		})
	}
	return findings
}

func auditMountSpecString(spec, origin string) []GuardrailFinding {
	if strings.Contains(strings.ToLower(spec), "docker.sock") ||
		strings.Contains(strings.ToLower(spec), "podman.sock") ||
		strings.Contains(strings.ToLower(spec), "containerd.sock") {
		return []GuardrailFinding{{
			Severity: SeverityBlock,
			Code:     "devcontainer_docker_sock",
			Message:  fmt.Sprintf("%s attempts to bind container runtime socket (hard blocked)", origin),
		}}
	}
	for _, part := range strings.Split(spec, ",") {
		k, v, ok := strings.Cut(strings.TrimSpace(part), "=")
		if !ok {
			continue
		}
		kl := strings.ToLower(strings.TrimSpace(k))
		if kl == "source" || kl == "src" {
			return auditMountSource(strings.TrimSpace(v), origin)
		}
	}
	// Colon-separated fallback `host:container[:opts]`
	if src, _, ok := strings.Cut(spec, ":"); ok {
		return auditMountSource(strings.TrimSpace(src), origin)
	}
	return nil
}

func auditMountSource(src, origin string) []GuardrailFinding {
	s := strings.TrimSpace(src)
	if s == "" {
		return nil
	}
	lower := strings.ToLower(filepath.ToSlash(s))
	if strings.Contains(lower, "docker.sock") ||
		strings.Contains(lower, "podman.sock") ||
		strings.Contains(lower, "containerd.sock") {
		return []GuardrailFinding{{
			Severity: SeverityBlock,
			Code:     "devcontainer_docker_sock",
			Message:  fmt.Sprintf("%s binds container runtime socket (hard blocked)", origin),
		}}
	}
	if reason := matchBlockedPathString(s); reason != "" {
		return []GuardrailFinding{{
			Severity: SeverityBlock,
			Code:     "devcontainer_sensitive_mount",
			Message:  fmt.Sprintf("%s binds sensitive host path (%s)", origin, reason),
		}}
	}
	if filepath.IsAbs(s) {
		if resolved, err := filepath.EvalSymlinks(s); err == nil {
			resLower := strings.ToLower(filepath.ToSlash(resolved))
			if strings.Contains(resLower, "docker.sock") ||
				strings.Contains(resLower, "podman.sock") ||
				strings.Contains(resLower, "containerd.sock") {
				return []GuardrailFinding{{
					Severity: SeverityBlock,
					Code:     "devcontainer_docker_sock",
					Message:  fmt.Sprintf("%s symlink resolves to container runtime socket (hard blocked)", origin),
				}}
			}
			if reason := matchBlockedPathString(resolved); reason != "" {
				return []GuardrailFinding{{
					Severity: SeverityBlock,
					Code:     "devcontainer_sensitive_mount",
					Message:  fmt.Sprintf("%s symlink resolves to sensitive host path (%s)", origin, reason),
				}}
			}
		}
	}
	return nil
}

func isBlockedCapability(raw string) bool {
	c := strings.ToUpper(strings.TrimSpace(raw))
	c = strings.TrimPrefix(c, "CAP_")
	return blockedCapabilities[c]
}

func isBlockedSecurityOpt(raw string) bool {
	s := strings.ToLower(strings.TrimSpace(raw))
	s = strings.ReplaceAll(s, ":", "=")
	return s == "seccomp=unconfined" || s == "apparmor=unconfined" || s == "label=disable"
}

func sanitizeMetaString(raw string, maxRunes int) string {
	return proto.RedactPreview(strings.TrimSpace(raw), maxRunes)
}

func sanitizeContainerFolder(raw string) string {
	s := strings.TrimSpace(raw)
	if s == "" || !strings.HasPrefix(s, "/") || hasControlChars(s) || strings.ContainsAny(s, ",;\"'`$") {
		return DefaultMountTarget
	}
	clean := filepath.ToSlash(filepath.Clean(s))
	if clean == "/" || !strings.HasPrefix(clean, "/") || len(clean) > 256 {
		return DefaultMountTarget
	}
	return clean
}
