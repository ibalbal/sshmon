package ptyhost

import (
	"fmt"
	"sort"
	"strings"
)

type ptyEnvKV struct {
	key string
	val string
}

var blockedPTYEnvKeys = map[string]struct{}{
	// Shell startup / parsing injection
	"BASH_ENV":       {},
	"ENV":            {},
	"IFS":            {},
	"CDPATH":         {},
	"GLOBIGNORE":     {},
	"PROMPT_COMMAND": {},
	"PS4":            {},
	"SHELLOPTS":      {},
	"BASHOPTS":       {},
	"ZDOTDIR":        {},
	"FPATH":          {},
	"SHELL":          {},
	"PATH":           {},
	// Dynamic linker / glibc loader injection
	"GCONV_PATH":       {},
	"GETCONF_DIR":      {},
	"GLIBC_TUNABLES":   {},
	"HOSTALIASES":      {},
	"LOCALDOMAIN":      {},
	"LOCPATH":          {},
	"MALLOC_TRACE":     {},
	"NIS_PATH":         {},
	"NLSPATH":          {},
	"RESOLV_HOST_CONF": {},
	"RES_OPTIONS":      {},
	// Interpreter / runtime / crypto / git command injection
	"PYTHONPATH":               {},
	"PYTHONSTARTUP":            {},
	"PYTHONHOME":               {},
	"NODE_OPTIONS":             {},
	"NODE_PATH":                {},
	"PERL5OPT":                 {},
	"PERL5LIB":                 {},
	"PERLLIB":                  {},
	"RUBYOPT":                  {},
	"RUBYLIB":                  {},
	"JAVA_TOOL_OPTIONS":        {},
	"_JAVA_OPTIONS":            {},
	"JDK_JAVA_OPTIONS":         {},
	"DOTNET_STARTUP_HOOKS":     {},
	"COR_ENABLE_PROFILING":     {},
	"COR_PROFILER":             {},
	"CORECLR_ENABLE_PROFILING": {},
	"CORECLR_PROFILER":         {},
	"OPENSSL_CONF":             {},
	"OPENSSL_ENGINES":          {},
	"GIT_SSH_COMMAND":          {},
	"GIT_EXEC_PATH":            {},
	"GIT_TEMPLATE_DIR":         {},
	"GIT_EXTERNAL_DIFF":        {},
	// Windows system / shell lookup hijacking
	"COMSPEC":      {},
	"PATHEXT":      {},
	"PSMODULEPATH": {},
	"SYSTEMROOT":   {},
	"WINDIR":       {},
}

var blockedPTYEnvPrefixes = []string{
	"LD_",
	"DYLD_",
	"BASH_FUNC_",
}

func isValidPTYEnvKey(key string) bool {
	if len(key) == 0 || len(key) > maxPTYEnvKeyBytes {
		return false
	}
	for i := 0; i < len(key); i++ {
		ch := key[i]
		isAlpha := (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z')
		isDigit := ch >= '0' && ch <= '9'
		if i == 0 {
			if !isAlpha && ch != '_' {
				return false
			}
			continue
		}
		if !isAlpha && !isDigit && ch != '_' {
			return false
		}
	}
	return true
}

func isForbiddenPTYEnvKey(key string) bool {
	upper := strings.ToUpper(key)
	if _, blocked := blockedPTYEnvKeys[upper]; blocked {
		return true
	}
	for _, prefix := range blockedPTYEnvPrefixes {
		if strings.HasPrefix(upper, prefix) {
			return true
		}
	}
	return false
}

func isUTF8LocaleValue(val string) bool {
	upper := strings.ToUpper(strings.TrimSpace(val))
	return strings.Contains(upper, "UTF-8") || strings.Contains(upper, "UTF8")
}

// mergeUnixPTYEnv builds a Unix PTY process environment from base, preserving inherited proxy
// variables untouched unless explicitly present in overrides (N10) while keeping UTF-8 locale
// setup intact.
func mergeUnixPTYEnv(base []string, term string, overrides []ptyEnvKV, fallbackUTF8 func() string) []string {
	overrideIdx := make(map[string]string, len(overrides))
	effectiveTerm := SanitizeTerm(term)
	for _, kv := range overrides {
		if kv.key == "TERM" {
			effectiveTerm = SanitizeTerm(kv.val)
			continue
		}
		if kv.key == "LANG" && !isUTF8LocaleValue(kv.val) {
			continue
		}
		overrideIdx[kv.key] = kv.val
	}

	out := make([]string, 0, len(base)+len(overrides)+3)
	hasUTF8Lang := false
	hasColorTerm := false
	for _, kv := range base {
		k, val, ok := strings.Cut(kv, "=")
		if !ok || k == "" {
			continue
		}
		if k == "TERM" || strings.HasPrefix(k, "LC_") {
			// Strip TERM and all LC_* (especially LC_ALL=C inherited from daemon supervisor,
			// which otherwise overrides LANG and forces 7-bit ASCII '?' output in ls/shells).
			continue
		}
		if _, overridden := overrideIdx[k]; overridden {
			continue
		}
		if k == "LANG" {
			if isUTF8LocaleValue(val) {
				hasUTF8Lang = true
				out = append(out, kv)
			}
			continue
		}
		if k == "COLORTERM" {
			hasColorTerm = true
		}
		out = append(out, kv)
	}

	for _, kv := range overrides {
		if kv.key == "TERM" {
			continue
		}
		if kv.key == "LANG" {
			if isUTF8LocaleValue(kv.val) {
				hasUTF8Lang = true
				out = append(out, kv.key+"="+kv.val)
			}
			continue
		}
		if strings.HasPrefix(kv.key, "LC_") {
			if isUTF8LocaleValue(kv.val) {
				out = append(out, kv.key+"="+kv.val)
			}
			continue
		}
		if kv.key == "COLORTERM" {
			hasColorTerm = true
		}
		out = append(out, kv.key+"="+kv.val)
	}

	if !hasUTF8Lang && fallbackUTF8 != nil {
		if verified := fallbackUTF8(); verified != "" {
			out = append(out, "LANG="+verified)
		}
	}
	if !hasColorTerm {
		out = append(out, "COLORTERM=truecolor")
	}
	out = append(out, "TERM="+effectiveTerm)
	return out
}

// mergeWindowsPTYEnv builds a Windows PTY process environment from base, deduplicating override
// keys case-insensitively so CreateProcessW never receives duplicate keys differing only in case,
// and leaving inherited proxy variables untouched unless explicitly in overrides (N10).
func mergeWindowsPTYEnv(base []string, term string, overrides []ptyEnvKV) []string {
	deduped := make([]ptyEnvKV, 0, len(overrides))
	posByUpper := make(map[string]int, len(overrides))
	effectiveTerm := SanitizeTerm(term)
	for _, kv := range overrides {
		upper := strings.ToUpper(kv.key)
		if upper == "TERM" {
			effectiveTerm = SanitizeTerm(kv.val)
			continue
		}
		if idx, exists := posByUpper[upper]; exists {
			deduped[idx] = kv
		} else {
			posByUpper[upper] = len(deduped)
			deduped = append(deduped, kv)
		}
	}

	out := make([]string, 0, len(base)+len(deduped)+2)
	hasColorTerm := false
	for _, kv := range base {
		k, _, ok := strings.Cut(kv, "=")
		if !ok || k == "" {
			continue
		}
		upper := strings.ToUpper(k)
		if upper == "TERM" {
			continue
		}
		if _, overridden := posByUpper[upper]; overridden {
			continue
		}
		if upper == "COLORTERM" {
			hasColorTerm = true
		}
		out = append(out, kv)
	}
	for _, kv := range deduped {
		if strings.EqualFold(kv.key, "COLORTERM") {
			hasColorTerm = true
		}
		out = append(out, kv.key+"="+kv.val)
	}
	if !hasColorTerm {
		out = append(out, "COLORTERM=truecolor")
	}
	out = append(out, "TERM="+effectiveTerm)
	return out
}

// sanitizePTYEnvOverrides validates and sorts custom PTY environment overrides, rejecting
// malformed keys/values and dangerous loader/shell/runtime injection variables.
// Inherited user proxy variables (HTTP_PROXY/HTTPS_PROXY/NO_PROXY/ALL_PROXY) are never altered
// unless explicitly specified in overrides (per N10).
func sanitizePTYEnvOverrides(overrides map[string]string) ([]ptyEnvKV, error) {
	if len(overrides) == 0 {
		return nil, nil
	}
	if len(overrides) > maxPTYEnvOverrides {
		return nil, fmt.Errorf("too many pty env overrides (%d > %d)", len(overrides), maxPTYEnvOverrides)
	}
	keys := make([]string, 0, len(overrides))
	for k := range overrides {
		if strings.ContainsRune(k, '=') || strings.ContainsRune(k, 0) || !isValidPTYEnvKey(k) {
			return nil, fmt.Errorf("invalid pty env variable key %q", k)
		}
		if isForbiddenPTYEnvKey(k) {
			return nil, fmt.Errorf("forbidden pty env variable %q", k)
		}
		v := overrides[k]
		if strings.ContainsRune(v, 0) {
			return nil, fmt.Errorf("invalid NUL byte in pty env variable %q", k)
		}
		if len(v) > maxPTYEnvValueBytes {
			return nil, fmt.Errorf("pty env variable %q exceeds max length (%d)", k, maxPTYEnvValueBytes)
		}
		keys = append(keys, k)
	}
	sort.Strings(keys)
	out := make([]ptyEnvKV, 0, len(keys))
	for _, k := range keys {
		out = append(out, ptyEnvKV{key: k, val: overrides[k]})
	}
	return out, nil
}
