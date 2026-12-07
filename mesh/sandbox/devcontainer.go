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
		Image:           doc.Image,
		WorkspaceFolder: sanitizeContainerFolder(doc.WorkspaceFolder),
		RemoteUser:      sanitizeMetaString(doc.RemoteUser, 64),
		ForwardPorts:    ports,
		EnvKeys:         envKeys,
	}

	if doc.Image != "" {
		if err := ValidateDockerImage(doc.Image); err != nil {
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

func normalizeDockerLongFlag(lowerFlag string) string {
	switch lowerFlag {
	case "-privileged":
		return "--privileged"
	case "-pid":
		return "--pid"
	case "-net":
		return "--net"
	case "-network":
		return "--network"
	case "-ipc":
		return "--ipc"
	case "-uts":
		return "--uts"
	case "-userns":
		return "--userns"
	case "-cgroupns":
		return "--cgroupns"
	case "-cap-add":
		return "--cap-add"
	case "-security-opt":
		return "--security-opt"
	case "-device":
		return "--device"
	case "-device-cgroup-rule":
		return "--device-cgroup-rule"
	case "-volume":
		return "--volume"
	case "-volumes-from":
		return "--volumes-from"
	case "-mount":
		return "--mount"
	case "-gpus":
		return "--gpus"
	case "-user":
		return "--user"
	default:
		return lowerFlag
	}
}

func isExplicitBoolFalse(lowerVal string) bool {
	return lowerVal == "false" || lowerVal == "0" || lowerVal == "f"
}

func isExplicitBoolTrue(lowerVal string) bool {
	return lowerVal == "true" || lowerVal == "1" || lowerVal == "t"
}

func isHostOrContainerNamespace(lowerVal string) bool {
	return lowerVal == "host" || strings.HasPrefix(lowerVal, "container:")
}

func isRootUserSpec(raw string) bool {
	s := strings.TrimSpace(raw)
	if unq, err := stripMatchingQuotes(s); err == nil {
		s = strings.TrimSpace(unq)
	}
	if s == "" {
		return false
	}
	uid, gid, hasGID := strings.Cut(strings.ToLower(s), ":")
	uid = strings.TrimSpace(uid)
	if uid == "0" || uid == "root" {
		return true
	}
	if hasGID {
		gid = strings.TrimSpace(gid)
		if gid == "0" || gid == "root" {
			return true
		}
	}
	return false
}

func auditRunArgs(args []string) []GuardrailFinding {
	var findings []GuardrailFinding
	for i := 0; i < len(args); i++ {
		if hasControlChars(args[i]) {
			findings = append(findings, GuardrailFinding{
				Severity: SeverityBlock,
				Code:     "devcontainer_runarg_control_char",
				Message:  "runArgs contains control characters (hard blocked)",
			})
			continue
		}
		raw := strings.TrimSpace(args[i])
		if raw == "" {
			continue
		}
		lower := strings.ToLower(raw)

		// Split flag=value and normalize single-dash long-flag aliases (e.g. -net=host, -privileged).
		rawFlagName, flagVal, hasEq := strings.Cut(lower, "=")
		flagName := normalizeDockerLongFlag(rawFlagName)
		origVal := ""
		if hasEq {
			_, origVal, _ = strings.Cut(raw, "=")
			origVal = strings.TrimSpace(origVal)
			flagVal = strings.ToLower(origVal)
		}

		// Block any --privileged / -privileged unless explicitly set to false/0/f.
		if flagName == "--privileged" {
			if !hasEq || !isExplicitBoolFalse(flagVal) {
				findings = append(findings, GuardrailFinding{
					Severity: SeverityBlock,
					Code:     "devcontainer_privileged",
					Message:  "runArgs includes --privileged (hard blocked)",
				})
			}
			continue
		}

		// Consume a separate value token safely: check control chars and NEVER swallow
		// a subsequent flag token starting with '-' (e.g. ["--pid", "--privileged"]).
		nextVal := func(ownerFlag string) (string, string, bool) {
			if hasEq {
				if flagVal == "" {
					findings = append(findings, GuardrailFinding{
						Severity: SeverityBlock,
						Code:     "devcontainer_ambiguous_runarg",
						Message:  fmt.Sprintf("runArgs flag %s has empty value (hard blocked)", ownerFlag),
					})
					return "", "", false
				}
				return flagVal, origVal, true
			}
			if i+1 >= len(args) {
				findings = append(findings, GuardrailFinding{
					Severity: SeverityBlock,
					Code:     "devcontainer_ambiguous_runarg",
					Message:  fmt.Sprintf("runArgs flag %s is missing its value (hard blocked)", ownerFlag),
				})
				return "", "", false
			}
			cand := args[i+1]
			if hasControlChars(cand) {
				i++
				findings = append(findings, GuardrailFinding{
					Severity: SeverityBlock,
					Code:     "devcontainer_runarg_control_char",
					Message:  "runArgs contains control characters (hard blocked)",
				})
				return "", "", false
			}
			trimmed := strings.TrimSpace(cand)
			if trimmed == "" || strings.HasPrefix(trimmed, "-") {
				// Do NOT advance i so the next iteration still audits the flag token!
				findings = append(findings, GuardrailFinding{
					Severity: SeverityBlock,
					Code:     "devcontainer_ambiguous_runarg",
					Message:  fmt.Sprintf("runArgs flag %s followed by missing/flag token (hard blocked)", ownerFlag),
				})
				return "", "", false
			}
			i++
			return strings.ToLower(trimmed), trimmed, true
		}

		switch flagName {
		case "--pid":
			if lv, _, ok := nextVal(flagName); ok && isHostOrContainerNamespace(lv) {
				findings = append(findings, GuardrailFinding{
					Severity: SeverityBlock,
					Code:     "devcontainer_host_pid",
					Message:  fmt.Sprintf("runArgs includes --pid=%s (hard blocked)", sanitizeMetaString(lv, 48)),
				})
			}
		case "--network", "--net":
			if lv, _, ok := nextVal(flagName); ok && isHostOrContainerNamespace(lv) {
				findings = append(findings, GuardrailFinding{
					Severity: SeverityBlock,
					Code:     "devcontainer_host_network",
					Message:  fmt.Sprintf("runArgs includes %s=%s (hard blocked; violates N10 isolation)", flagName, sanitizeMetaString(lv, 48)),
				})
			}
		case "--ipc":
			if lv, _, ok := nextVal(flagName); ok && isHostOrContainerNamespace(lv) {
				findings = append(findings, GuardrailFinding{
					Severity: SeverityBlock,
					Code:     "devcontainer_host_ipc",
					Message:  fmt.Sprintf("runArgs includes --ipc=%s (hard blocked)", sanitizeMetaString(lv, 48)),
				})
			}
		case "--uts", "--userns", "--cgroupns":
			if lv, _, ok := nextVal(flagName); ok && isHostOrContainerNamespace(lv) {
				findings = append(findings, GuardrailFinding{
					Severity: SeverityBlock,
					Code:     "devcontainer_host_namespace",
					Message:  fmt.Sprintf("runArgs includes %s=%s (hard blocked)", flagName, sanitizeMetaString(lv, 48)),
				})
			}
		case "--cap-add":
			if _, ov, ok := nextVal(flagName); ok && isBlockedCapability(ov) {
				findings = append(findings, GuardrailFinding{
					Severity: SeverityBlock,
					Code:     "devcontainer_dangerous_cap",
					Message:  fmt.Sprintf("runArgs --cap-add=%s is blocked", sanitizeMetaString(ov, 48)),
				})
			}
		case "--security-opt":
			if _, ov, ok := nextVal(flagName); ok && isBlockedSecurityOpt(ov) {
				findings = append(findings, GuardrailFinding{
					Severity: SeverityBlock,
					Code:     "devcontainer_insecure_secopt",
					Message:  fmt.Sprintf("runArgs --security-opt=%s is blocked", sanitizeMetaString(ov, 64)),
				})
			}
		case "--device":
			_, _, _ = nextVal(flagName)
			findings = append(findings, GuardrailFinding{
				Severity: SeverityBlock,
				Code:     "devcontainer_host_device",
				Message:  "runArgs --device host device passthrough is blocked",
			})
		case "--device-cgroup-rule":
			_, _, _ = nextVal(flagName)
			findings = append(findings, GuardrailFinding{
				Severity: SeverityBlock,
				Code:     "devcontainer_device_cgroup_rule",
				Message:  "runArgs --device-cgroup-rule is blocked",
			})
		case "--gpus":
			_, _, _ = nextVal(flagName)
			findings = append(findings, GuardrailFinding{
				Severity: SeverityBlock,
				Code:     "devcontainer_host_gpus",
				Message:  "runArgs --gpus host GPU passthrough is blocked",
			})
		case "--volumes-from":
			_, _, _ = nextVal(flagName)
			findings = append(findings, GuardrailFinding{
				Severity: SeverityBlock,
				Code:     "devcontainer_volumes_from",
				Message:  "runArgs --volumes-from cross-container volume sharing is blocked",
			})
		case "--user", "-u":
			if _, ov, ok := nextVal(flagName); ok && isRootUserSpec(ov) {
				findings = append(findings, GuardrailFinding{
					Severity: SeverityBlock,
					Code:     "devcontainer_root_user",
					Message:  "runArgs root user override (--user 0/root) is blocked",
				})
			}
		case "-v", "--volume":
			if _, ov, ok := nextVal(flagName); ok {
				findings = append(findings, auditVolumeFlagValue(ov, "runArgs volume")...)
			}
		case "--mount":
			if _, ov, ok := nextVal(flagName); ok {
				findings = append(findings, auditMountSpecString(ov, "runArgs mount")...)
			}
		default:
			// Catch concatenated short flags: -v<spec> (incl. -v~/.ssh:/mnt, -v/etc:/mnt) and -u<spec> (-u0, -uroot).
			if strings.HasPrefix(raw, "-v") && len(raw) > 2 && !strings.HasPrefix(raw, "-v=") && !strings.HasPrefix(lower, "-volume") {
				findings = append(findings, auditVolumeFlagValue(raw[2:], "runArgs volume")...)
			} else if strings.HasPrefix(raw, "-u") && len(raw) > 2 && !strings.HasPrefix(raw, "-u=") &&
				!strings.HasPrefix(lower, "-user") && !strings.HasPrefix(lower, "-uts") && !strings.HasPrefix(lower, "-ulimit") {
				if isRootUserSpec(raw[2:]) {
					findings = append(findings, GuardrailFinding{
						Severity: SeverityBlock,
						Code:     "devcontainer_root_user",
						Message:  "runArgs root user override (-u 0/root) is blocked",
					})
				}
			}
		}
	}
	return findings
}

func auditVolumeFlagValue(val, origin string) []GuardrailFinding {
	if hasControlChars(val) {
		return []GuardrailFinding{{
			Severity: SeverityBlock,
			Code:     "devcontainer_runarg_control_char",
			Message:  fmt.Sprintf("%s contains control characters (hard blocked)", origin),
		}}
	}
	src, _, _ := strings.Cut(strings.TrimSpace(val), ":")
	return auditMountSource(src, origin)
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
			if hasControlChars(obj.Source) || hasControlChars(obj.Src) || hasControlChars(obj.Target) || hasControlChars(obj.Type) {
				findings = append(findings, GuardrailFinding{
					Severity: SeverityBlock,
					Code:     "devcontainer_invalid_mount",
					Message:  "mount object contains control characters (hard blocked)",
				})
				continue
			}
			// Audit BOTH source and src unconditionally so setting a benign source
			// cannot mask a dangerous src alias in the same object.
			if strings.TrimSpace(obj.Source) != "" {
				findings = append(findings, auditMountSource(obj.Source, "mounts")...)
			}
			if strings.TrimSpace(obj.Src) != "" {
				findings = append(findings, auditMountSource(obj.Src, "mounts")...)
			}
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

func splitMountCSVFields(spec string) ([]string, error) {
	var fields []string
	var cur strings.Builder
	var quote byte
	for i := 0; i < len(spec); i++ {
		c := spec[i]
		if quote != 0 {
			if c == quote {
				// Support doubled CSV quote escape ("" or '').
				if i+1 < len(spec) && spec[i+1] == quote {
					cur.WriteByte(c)
					i++
					continue
				}
				quote = 0
				cur.WriteByte(c)
				continue
			}
			cur.WriteByte(c)
			continue
		}
		switch c {
		case '"', '\'':
			quote = c
			cur.WriteByte(c)
		case ',':
			fields = append(fields, cur.String())
			cur.Reset()
		default:
			cur.WriteByte(c)
		}
	}
	if quote != 0 {
		return nil, errors.New("unbalanced quote in mount specification")
	}
	fields = append(fields, cur.String())
	return fields, nil
}

func stripMatchingQuotes(raw string) (string, error) {
	s := strings.TrimSpace(raw)
	if len(s) == 0 {
		return "", nil
	}
	if s[0] == '"' || s[0] == '\'' {
		q := s[0]
		if len(s) < 2 || s[len(s)-1] != q {
			return "", errors.New("unbalanced quote in mount value")
		}
		inner := s[1 : len(s)-1]
		if strings.IndexByte(inner, q) >= 0 {
			return "", errors.New("unexpected embedded quote in mount value")
		}
		return inner, nil
	}
	if strings.ContainsAny(s, `"'`) {
		return "", errors.New("unexpected quote in unquoted mount value")
	}
	return s, nil
}

func auditMountSpecString(spec, origin string) []GuardrailFinding {
	if hasControlChars(spec) {
		return []GuardrailFinding{{
			Severity: SeverityBlock,
			Code:     "devcontainer_invalid_mount",
			Message:  fmt.Sprintf("%s contains control characters (hard blocked)", origin),
		}}
	}
	var findings []GuardrailFinding
	if strings.Contains(strings.ToLower(spec), "docker.sock") ||
		strings.Contains(strings.ToLower(spec), "podman.sock") ||
		strings.Contains(strings.ToLower(spec), "containerd.sock") {
		findings = append(findings, GuardrailFinding{
			Severity: SeverityBlock,
			Code:     "devcontainer_docker_sock",
			Message:  fmt.Sprintf("%s attempts to bind container runtime socket (hard blocked)", origin),
		})
	}

	parts, err := splitMountCSVFields(spec)
	if err != nil {
		return append(findings, GuardrailFinding{
			Severity: SeverityBlock,
			Code:     "devcontainer_invalid_mount",
			Message:  fmt.Sprintf("%s has malformed quoting (%s)", origin, err.Error()),
		})
	}

	sawKVSource := false
	for _, rawPart := range parts {
		part := strings.TrimSpace(rawPart)
		if part == "" {
			continue
		}
		// Unwrap full CSV-quoted token such as `"source=/etc"`.
		if (part[0] == '"' || part[0] == '\'') && len(part) >= 2 && part[len(part)-1] == part[0] {
			unq, uerr := stripMatchingQuotes(part)
			if uerr != nil {
				findings = append(findings, GuardrailFinding{
					Severity: SeverityBlock,
					Code:     "devcontainer_invalid_mount",
					Message:  fmt.Sprintf("%s has malformed quoted field (hard blocked)", origin),
				})
				continue
			}
			part = strings.TrimSpace(unq)
		}
		k, v, ok := strings.Cut(part, "=")
		if !ok {
			continue
		}
		kl := strings.ToLower(strings.TrimSpace(k))
		if kl == "source" || kl == "src" {
			sawKVSource = true
			findings = append(findings, auditMountSource(v, origin)...)
		}
	}
	if !sawKVSource {
		// Colon-separated fallback `host:container[:opts]`
		if src, _, ok := strings.Cut(strings.TrimSpace(spec), ":"); ok {
			findings = append(findings, auditMountSource(src, origin)...)
		}
	}
	return findings
}

func isRuntimeSocketPath(p string) bool {
	lower := strings.ToLower(filepath.ToSlash(p))
	return strings.Contains(lower, "docker.sock") ||
		strings.Contains(lower, "podman.sock") ||
		strings.Contains(lower, "containerd.sock")
}

// resolveDeepestAncestorSymlinks walks upward from absPath until an existing
// ancestor is found, evaluates symlinks on that ancestor, and rejoins any
// non-existent trailing segments. Fails closed on non-ENOENT stat errors or
// dangling/looping symlinks.
func resolveDeepestAncestorSymlinks(absPath string) (string, error) {
	cur := filepath.Clean(absPath)
	var trailing []string
	for {
		linfo, err := os.Lstat(cur)
		if err == nil {
			resolved, rerr := filepath.EvalSymlinks(cur)
			if rerr != nil {
				// Dangling symlink, ELOOP, or permission failure -> fail closed.
				return "", fmt.Errorf("cannot resolve symlink for %s (mode=%s): %w", filepath.Base(cur), linfo.Mode().Type(), rerr)
			}
			for i := len(trailing) - 1; i >= 0; i-- {
				resolved = filepath.Join(resolved, trailing[i])
			}
			return filepath.Clean(resolved), nil
		}
		if !errors.Is(err, os.ErrNotExist) {
			return "", err
		}
		parent := filepath.Dir(cur)
		if parent == cur {
			return filepath.Clean(absPath), nil
		}
		trailing = append(trailing, filepath.Base(cur))
		cur = parent
	}
}

func auditMountSource(src, origin string) []GuardrailFinding {
	if hasControlChars(src) {
		return []GuardrailFinding{{
			Severity: SeverityBlock,
			Code:     "devcontainer_invalid_mount",
			Message:  fmt.Sprintf("%s contains control characters (hard blocked)", origin),
		}}
	}
	unquoted, err := stripMatchingQuotes(src)
	if err != nil {
		return []GuardrailFinding{{
			Severity: SeverityBlock,
			Code:     "devcontainer_invalid_mount",
			Message:  fmt.Sprintf("%s has malformed mount source quoting (hard blocked)", origin),
		}}
	}
	s := strings.TrimSpace(unquoted)
	if s == "" {
		return nil
	}
	if isRuntimeSocketPath(s) {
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
		resolved, rerr := resolveDeepestAncestorSymlinks(s)
		if rerr != nil {
			return []GuardrailFinding{{
				Severity: SeverityBlock,
				Code:     "devcontainer_mount_unresolvable",
				Message:  fmt.Sprintf("%s host mount path cannot be safely resolved (%s)", origin, proto.RedactPreview(rerr.Error(), 120)),
			}}
		}
		if isRuntimeSocketPath(resolved) {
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
	k, v, hasEq := strings.Cut(s, "=")
	k = strings.TrimSpace(k)
	v = strings.TrimSpace(v)
	switch k {
	case "seccomp", "apparmor", "systempaths":
		return hasEq && v == "unconfined"
	case "label":
		return hasEq && v == "disable"
	case "no-new-privileges":
		// Plain "no-new-privileges" or "=true|1|t" is safe; "=false|0|f" or unknown values are blocked.
		return hasEq && !isExplicitBoolTrue(v)
	default:
		return false
	}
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
