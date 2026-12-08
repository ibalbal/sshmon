package agent

import (
	"bytes"
	"context"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"time"
)

const (
	loginShellProbeTimeout   = 1500 * time.Millisecond
	maxLoginShellOutputBytes = 64 * 1024
	loginShellPathBegin      = "__AIRTTY_PATH_BEGIN__"
	loginShellPathEnd        = "__AIRTTY_PATH_END__"
)

var (
	loginShellProbeMu    sync.Mutex
	loginShellCacheMu    sync.Mutex
	loginShellCacheKey   string
	loginShellCacheSet   bool
	loginShellCacheValue string
)

func resetLoginShellCacheForTest() {
	loginShellCacheMu.Lock()
	loginShellCacheKey, loginShellCacheSet, loginShellCacheValue = "", false, ""
	loginShellCacheMu.Unlock()
}

func lookupLoginShellCache(key string) (string, bool) {
	loginShellCacheMu.Lock()
	defer loginShellCacheMu.Unlock()
	if loginShellCacheSet && loginShellCacheKey == key {
		return loginShellCacheValue, true
	}
	return "", false
}

func (c pathResolverConfig) loginShellDisabled() bool {
	if c.getenv == nil {
		return true
	}
	v := strings.ToLower(strings.TrimSpace(c.getenv(DisableLoginShellProbeEnv)))
	return v == "1" || v == "true" || v == "yes"
}

func (c pathResolverConfig) effectiveShell() string {
	if c.getenv != nil {
		raw := sanitizePathEntry(c.getenv("SHELL"))
		if raw != "" && c.isAbsPath(raw) && isAllowedLoginShell(raw) && c.isExecutableFile(raw) {
			return raw
		}
	}
	if c.goos == "darwin" {
		return "/bin/zsh"
	}
	return "/bin/sh"
}

func isAllowedLoginShell(shellPath string) bool {
	switch filepath.Base(shellPath) {
	case "sh", "zsh", "bash", "dash", "ksh", "ash":
		return true
	default:
		return false
	}
}

func probeCachedLoginShellPATH(shell, homeDir string) string {
	key := shell + "\x00" + homeDir
	if val, ok := lookupLoginShellCache(key); ok {
		return val
	}
	loginShellProbeMu.Lock()
	defer loginShellProbeMu.Unlock()
	if val, ok := lookupLoginShellCache(key); ok {
		return val
	}
	resolved := runBoundedLoginShellProbe(shell)
	loginShellCacheMu.Lock()
	loginShellCacheKey, loginShellCacheValue, loginShellCacheSet = key, resolved, true
	loginShellCacheMu.Unlock()
	return resolved
}

func runBoundedLoginShellProbe(shell string) string {
	if !strings.HasPrefix(shell, "/") || !isAllowedLoginShell(shell) {
		return ""
	}
	ctx, cancel := context.WithTimeout(context.Background(), loginShellProbeTimeout)
	defer cancel()
	cmd := exec.CommandContext(ctx, shell, "-lc", fmt.Sprintf(`printf '%s%%s%s' "$PATH"`, loginShellPathBegin, loginShellPathEnd))
	stdout := &limitedBuffer{limit: maxLoginShellOutputBytes}
	cmd.Stdout = stdout
	cmd.Stderr = io.Discard
	if err := cmd.Run(); err != nil && stdout.buf.Len() == 0 {
		return ""
	}
	return extractSanitizedShellPATH(stdout.buf.String(), string(os.PathListSeparator))
}

func extractSanitizedShellPATH(raw, sep string) string {
	start := strings.LastIndex(raw, loginShellPathBegin)
	if start < 0 {
		return ""
	}
	after := raw[start+len(loginShellPathBegin):]
	end := strings.Index(after, loginShellPathEnd)
	if end < 0 {
		return ""
	}
	seen := make(map[string]struct{}, 32)
	out := make([]string, 0, 32)
	for _, part := range strings.Split(after[:end], sep) {
		if len(out) >= maxPathEntries {
			break
		}
		cleaned := sanitizePathEntry(part)
		if !strings.HasPrefix(cleaned, "/") {
			continue
		}
		if _, dup := seen[cleaned]; dup {
			continue
		}
		seen[cleaned] = struct{}{}
		out = append(out, cleaned)
	}
	return strings.Join(out, sep)
}

type limitedBuffer struct {
	buf   bytes.Buffer
	limit int
}

func (l *limitedBuffer) Write(p []byte) (int, error) {
	rem := l.limit - l.buf.Len()
	if rem <= 0 {
		return len(p), nil
	}
	if len(p) > rem {
		_, err := l.buf.Write(p[:rem])
		return len(p), err
	}
	return l.buf.Write(p)
}
