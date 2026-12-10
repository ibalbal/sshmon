package ptyhost

import (
	"crypto/rand"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"time"

	"sshmon/mesh/proto"
)

// LaunchSpec carries validated optional launch parameters for Unix and Windows PTYs.
type LaunchSpec struct {
	Cwd     string
	Command string
	Args    []string
	Env     map[string]string
	Term    string
	// ProcessEnv and Stderr are supplied by trusted in-process launchers.
	ProcessEnv           []string  `json:"-"`
	Stderr               io.Writer `json:"-"`
	TerminateProcessOnly bool      `json:"-"`
}

func validatePTYCwd(raw string) (string, error) {
	cwd := strings.TrimSpace(raw)
	if cwd == "" {
		return "", nil
	}
	if strings.ContainsRune(cwd, 0) {
		return "", errors.New("invalid NUL byte in pty cwd")
	}
	if !filepath.IsAbs(cwd) {
		return "", fmt.Errorf("pty cwd %q must be an absolute path", cwd)
	}
	resolved, err := filepath.EvalSymlinks(cwd)
	if err != nil {
		return "", fmt.Errorf("invalid pty cwd %q: %w", cwd, err)
	}
	st, err := os.Stat(resolved)
	if err != nil {
		return "", fmt.Errorf("invalid pty cwd %q: %w", cwd, err)
	}
	if !st.IsDir() {
		return "", fmt.Errorf("pty cwd %q is not a directory", cwd)
	}
	return resolved, nil
}

func validatePTYCommand(rawCmd string, rawArgs []string) (string, []string, error) {
	cmd := strings.TrimSpace(rawCmd)
	if cmd == "" {
		if len(rawArgs) > 0 {
			return "", nil, errors.New("pty args require an explicit command")
		}
		return "", nil, nil
	}
	if strings.ContainsAny(cmd, "\x00\r\n") {
		return "", nil, errors.New("invalid control character in pty command")
	}
	if len(rawArgs) > maxPTYCommandArgs {
		return "", nil, fmt.Errorf("too many pty args (%d > %d)", len(rawArgs), maxPTYCommandArgs)
	}
	args := make([]string, len(rawArgs))
	for i, a := range rawArgs {
		if strings.ContainsRune(a, 0) {
			return "", nil, fmt.Errorf("invalid NUL byte in pty arg %d", i)
		}
		args[i] = a
	}
	return cmd, args, nil
}

func validatePTYLaunchSpec(spec LaunchSpec) (LaunchSpec, []ptyEnvKV, error) {
	cwd, err := validatePTYCwd(spec.Cwd)
	if err != nil {
		return LaunchSpec{}, nil, err
	}
	cmd, args, err := validatePTYCommand(spec.Command, spec.Args)
	if err != nil {
		return LaunchSpec{}, nil, err
	}
	envKVs, err := sanitizePTYEnvOverrides(spec.Env)
	if err != nil {
		return LaunchSpec{}, nil, err
	}
	clean := LaunchSpec{
		Cwd:                  cwd,
		Command:              cmd,
		Args:                 args,
		Term:                 SanitizeTerm(spec.Term),
		ProcessEnv:           spec.ProcessEnv,
		Stderr:               spec.Stderr,
		TerminateProcessOnly: spec.TerminateProcessOnly,
	}
	if len(envKVs) > 0 {
		clean.Env = make(map[string]string, len(envKVs))
		for _, kv := range envKVs {
			clean.Env[kv.key] = kv.val
		}
	}
	return clean, envKVs, nil
}

func sanitizePTYLabels(raw map[string]string) map[string]string {
	if len(raw) == 0 {
		return nil
	}
	keys := make([]string, 0, len(raw))
	for k := range raw {
		keys = append(keys, k)
	}
	sort.Strings(keys)
	out := make(map[string]string, min(len(raw), maxPTYLabels))
	for _, k := range keys {
		if len(out) >= maxPTYLabels {
			break
		}
		ck := strings.TrimSpace(k)
		if ck == "" || len(ck) > maxPTYLabelKeyBytes || strings.ContainsRune(ck, 0) {
			continue
		}
		cv := strings.TrimSpace(raw[k])
		if len(cv) > maxPTYLabelValueBytes {
			cv = cv[:maxPTYLabelValueBytes]
		}
		if strings.ContainsRune(cv, 0) {
			continue
		}
		out[ck] = cv
	}
	if len(out) == 0 {
		return nil
	}
	return out
}

func cloneStringMap(in map[string]string) map[string]string {
	if len(in) == 0 {
		return nil
	}
	out := make(map[string]string, len(in))
	for k, v := range in {
		out[k] = v
	}
	return out
}

func SanitizeSessionID(raw string) string {
	s := strings.TrimSpace(raw)
	if s == "" || len(s) > 128 {
		return ""
	}
	for i := 0; i < len(s); i++ {
		ch := s[i]
		if !((ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') || (ch >= '0' && ch <= '9') || ch == '-' || ch == '_') {
			return ""
		}
	}
	return s
}

func GenerateSessionID() string {
	var b [12]byte
	if _, err := rand.Read(b[:]); err != nil {
		return fmt.Sprintf("mpty-%d", time.Now().UnixNano())
	}
	return "mpty-" + hex.EncodeToString(b[:])
}

func NormalizeAttachMode(raw string) (string, error) {
	mode := strings.ToLower(strings.TrimSpace(raw))
	switch mode {
	case "", proto.PTYAttachAttach:
		return proto.PTYAttachAttach, nil
	case proto.PTYAttachCreate, proto.PTYAttachObserve, proto.PTYAttachTakeover:
		return mode, nil
	default:
		return "", fmt.Errorf("invalid attachMode %q", raw)
	}
}

func normalizePTYWriteMode(raw string) (string, error) {
	mode := strings.ToLower(strings.TrimSpace(raw))
	switch mode {
	case "", proto.PTYWriteModeExclusive:
		return proto.PTYWriteModeExclusive, nil
	case proto.PTYWriteModeShared:
		return proto.PTYWriteModeShared, nil
	default:
		return "", fmt.Errorf("invalid writeMode %q", raw)
	}
}

func firstNonEmptyString(values ...string) string {
	for _, v := range values {
		if t := strings.TrimSpace(v); t != "" {
			return t
		}
	}
	return ""
}

// SanitizeTerm returns t when it is a plausible TERM name, else "xterm-256color".
func SanitizeTerm(t string) string {
	t = strings.TrimSpace(t)
	if t == "" || len(t) > 64 {
		return "xterm-256color"
	}
	for i := 0; i < len(t); i++ {
		ch := t[i]
		if !((ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') || (ch >= '0' && ch <= '9') || ch == '-' || ch == '_' || ch == '.') {
			return "xterm-256color"
		}
	}
	return t
}
