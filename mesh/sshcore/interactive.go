package sshcore

import (
	"context"
	"fmt"
	"strings"
	"time"

	"golang.org/x/crypto/ssh"
)

// RemoteLocalePlan describes a negotiated UTF-8 locale on a remote SSH host.
type RemoteLocalePlan struct {
	Lang            string `json:"lang"`
	LCCType         string `json:"lcCtype"`
	DefaultIsUTF8   bool   `json:"defaultIsUTF8"`
	ProbedAvailable bool   `json:"probedAvailable"`
}

// NormalizePersistentSessionMode normalizes persistent remote session mode strings.
func NormalizePersistentSessionMode(raw string) string {
	switch strings.ToLower(strings.TrimSpace(raw)) {
	case PersistentSessionTmux:
		return PersistentSessionTmux
	case PersistentSessionZellij:
		return PersistentSessionZellij
	case PersistentSessionAuto:
		return PersistentSessionAuto
	default:
		return PersistentSessionNone
	}
}

// SanitizePersistentSessionName restricts a session identifier to [A-Za-z0-9._-] (zero shell injection).
func SanitizePersistentSessionName(raw string) string {
	var b strings.Builder
	for _, r := range strings.TrimSpace(raw) {
		if (r >= 'a' && r <= 'z') ||
			(r >= 'A' && r <= 'Z') ||
			(r >= '0' && r <= '9') ||
			r == '.' || r == '_' || r == '-' {
			b.WriteRune(r)
			if b.Len() >= 64 {
				break
			}
		}
	}
	if b.Len() == 0 {
		return "sshmon"
	}
	return b.String()
}

func isUTF8LocaleToken(s string) bool {
	u := strings.ToUpper(strings.TrimSpace(s))
	return strings.Contains(u, "UTF-8") || strings.Contains(u, "UTF8")
}

func canonicalizeLocaleName(raw string) string {
	s := strings.TrimSpace(raw)
	if strings.HasSuffix(s, ".utf8") {
		return strings.TrimSuffix(s, ".utf8") + ".UTF-8"
	}
	return s
}

// SelectBestUTF8Locale chooses the best available UTF-8 locale from `locale` + `locale -a` output.
func SelectBestUTF8Locale(preferred string, currentLang string, currentCType string, available []string) RemoteLocalePlan {
	defaultUTF8 := isUTF8LocaleToken(currentCType) || (currentCType == "" && isUTF8LocaleToken(currentLang))
	pref := canonicalizeLocaleName(preferred)
	if pref == "" {
		pref = "en_US.UTF-8"
	}

	normMap := make(map[string]string, len(available))
	var anyUTF8 string
	for _, raw := range available {
		trimmed := strings.TrimSpace(raw)
		if trimmed == "" {
			continue
		}
		canon := canonicalizeLocaleName(trimmed)
		key := strings.ToUpper(strings.ReplaceAll(canon, "-", ""))
		if _, exists := normMap[key]; !exists {
			normMap[key] = canon
		}
		if anyUTF8 == "" && isUTF8LocaleToken(canon) {
			anyUTF8 = canon
		}
	}

	if len(normMap) == 0 {
		// Remote lacked `locale -a` (e.g. minimal BusyBox); fall back to C.UTF-8 / en_US.UTF-8 best-effort.
		chosen := pref
		if defaultUTF8 && isUTF8LocaleToken(currentLang) {
			chosen = currentLang
		}
		return RemoteLocalePlan{
			Lang:            chosen,
			LCCType:         chosen,
			DefaultIsUTF8:   defaultUTF8,
			ProbedAvailable: false,
		}
	}

	candidates := []string{pref, "en_US.UTF-8", "C.UTF-8", "UTF-8", "zh_CN.UTF-8"}
	if isUTF8LocaleToken(currentLang) {
		candidates = append([]string{currentLang}, candidates...)
	}
	for _, cand := range candidates {
		key := strings.ToUpper(strings.ReplaceAll(canonicalizeLocaleName(cand), "-", ""))
		if matched, ok := normMap[key]; ok {
			return RemoteLocalePlan{
				Lang:            matched,
				LCCType:         matched,
				DefaultIsUTF8:   defaultUTF8,
				ProbedAvailable: true,
			}
		}
	}
	if anyUTF8 != "" {
		return RemoteLocalePlan{
			Lang:            anyUTF8,
			LCCType:         anyUTF8,
			DefaultIsUTF8:   defaultUTF8,
			ProbedAvailable: true,
		}
	}

	return RemoteLocalePlan{
		Lang:            pref,
		LCCType:         pref,
		DefaultIsUTF8:   defaultUTF8,
		ProbedAvailable: false,
	}
}

const localeProbeScript = `printf 'CUR_LANG=%s\nCUR_CTYPE=%s\n---AVAIL---\n' "${LANG:-}" "${LC_CTYPE:-}"; locale -a 2>/dev/null | grep -i 'utf-\?8' | head -n 64`

// NegotiateUTF8Locale probes (and caches on pc's poolEntry) the remote host's supported UTF-8 locale.
func NegotiateUTF8Locale(ctx context.Context, pc *PooledClient, preferred string) RemoteLocalePlan {
	cacheKey := strings.ToLower(strings.TrimSpace(preferred))
	if pc != nil && pc.entry != nil {
		pc.entry.localeMu.Lock()
		if pc.entry.localeMap != nil {
			if cached, ok := pc.entry.localeMap[cacheKey]; ok {
				pc.entry.localeMu.Unlock()
				return cached
			}
		}
		pc.entry.localeMu.Unlock()
	}

	var client *ssh.Client
	if pc != nil {
		client = pc.Client()
	}
	if client == nil {
		return SelectBestUTF8Locale(preferred, "", "", nil)
	}

	probeCtx, cancel := context.WithTimeout(ctx, 2*time.Second)
	out, err := runShortProbeCommand(probeCtx, client, localeProbeScript)
	cancel()
	if err != nil && out == "" {
		return SelectBestUTF8Locale(preferred, "", "", nil)
	}

	var curLang, curCType string
	var avail []string
	inAvail := false
	for _, line := range strings.Split(out, "\n") {
		trimmed := strings.TrimSpace(line)
		if trimmed == "---AVAIL---" {
			inAvail = true
			continue
		}
		if !inAvail {
			if strings.HasPrefix(trimmed, "CUR_LANG=") {
				curLang = strings.TrimSpace(strings.TrimPrefix(trimmed, "CUR_LANG="))
			} else if strings.HasPrefix(trimmed, "CUR_CTYPE=") {
				curCType = strings.TrimSpace(strings.TrimPrefix(trimmed, "CUR_CTYPE="))
			}
			continue
		}
		if trimmed != "" {
			avail = append(avail, trimmed)
		}
	}

	plan := SelectBestUTF8Locale(preferred, curLang, curCType, avail)
	if pc != nil && pc.entry != nil {
		pc.entry.localeMu.Lock()
		if pc.entry.localeMap == nil {
			pc.entry.localeMap = make(map[string]RemoteLocalePlan)
		}
		pc.entry.localeMap[cacheKey] = plan
		pc.entry.localeMu.Unlock()
	}
	return plan
}

// BuildInteractiveShellCommand returns an optional remote shell bootstrap command when persistent
// remote session wrapping (`tmux` / `zellij` / `auto`) or explicit UTF-8 export fallback is needed.
// Returns "" when standard `sess.Shell()` is sufficient.
func BuildInteractiveShellCommand(locale RemoteLocalePlan, envAccepted bool, persistentMode string, persistentName string) string {
	mode := NormalizePersistentSessionMode(persistentMode)
	needLocaleExport := !envAccepted && !locale.DefaultIsUTF8 && locale.ProbedAvailable && locale.Lang != ""
	if mode == PersistentSessionNone && !needLocaleExport {
		return ""
	}

	var envExports string
	if locale.Lang != "" && (mode != PersistentSessionNone || needLocaleExport) {
		safeLang := sanitizeLocaleToken(locale.Lang)
		safeCType := sanitizeLocaleToken(locale.LCCType)
		if safeCType == "" {
			safeCType = safeLang
		}
		if safeLang != "" {
			envExports = fmt.Sprintf("export LANG='%s' LC_CTYPE='%s'; ", safeLang, safeCType)
		}
	}

	loginShellFallback := `exec "${SHELL:-/bin/sh}" -l`
	sessionName := SanitizePersistentSessionName(persistentName)

	switch mode {
	case PersistentSessionTmux:
		return fmt.Sprintf(
			`%sif command -v tmux >/dev/null 2>&1; then exec tmux new-session -A -s '%s'; else %s; fi`,
			envExports, sessionName, loginShellFallback,
		)
	case PersistentSessionZellij:
		return fmt.Sprintf(
			`%sif command -v zellij >/dev/null 2>&1; then exec zellij attach -c '%s'; else %s; fi`,
			envExports, sessionName, loginShellFallback,
		)
	case PersistentSessionAuto:
		return fmt.Sprintf(
			`%sif command -v tmux >/dev/null 2>&1; then exec tmux new-session -A -s '%s'; elif command -v zellij >/dev/null 2>&1; then exec zellij attach -c '%s'; else %s; fi`,
			envExports, sessionName, sessionName, loginShellFallback,
		)
	default:
		return envExports + loginShellFallback
	}
}

func sanitizeLocaleToken(raw string) string {
	var b strings.Builder
	for _, r := range strings.TrimSpace(raw) {
		if (r >= 'a' && r <= 'z') ||
			(r >= 'A' && r <= 'Z') ||
			(r >= '0' && r <= '9') ||
			r == '.' || r == '_' || r == '-' || r == '@' {
			b.WriteRune(r)
		}
	}
	return b.String()
}

// StartInteractiveSession negotiates UTF-8 environment variables (`LANG`, `LC_CTYPE`, `COLORTERM`)
// and starts either `sess.Shell()` or a persistent `tmux`/`zellij` wrapped interactive shell on sess.
func StartInteractiveSession(ctx context.Context, pc *PooledClient, sess *ssh.Session, req ConnectionRequest) error {
	locale := NegotiateUTF8Locale(ctx, pc, req.PreferredLocale)

	envAccepted := true
	if locale.Lang != "" {
		if err := sess.Setenv("LANG", locale.Lang); err != nil {
			envAccepted = false
		}
	}
	if locale.LCCType != "" {
		if err := sess.Setenv("LC_CTYPE", locale.LCCType); err != nil {
			envAccepted = false
		}
	}
	_ = sess.Setenv("COLORTERM", "truecolor")

	cmd := BuildInteractiveShellCommand(locale, envAccepted, req.PersistentSessionMode, req.PersistentSessionName)
	if cmd == "" {
		return sess.Shell()
	}
	if err := sess.Start(cmd); err != nil {
		// Graceful fallback if remote restricted shell rejects exec command strings.
		return sess.Shell()
	}
	return nil
}

const remoteCWDProbeScript = `uid=$(id -u 2>/dev/null)
if [ -d /proc ]; then
  for p in $(ps -u "${uid:-$(whoami)}" -o pid=,tty=,comm= 2>/dev/null | awk '$2 != "?" && $2 != "??" && ($3 ~ /^(bash|zsh|fish|sh|dash|ash|ksh|nu|-bash|-zsh|-fish|-sh)$/) { print $1 }' | tail -r 2>/dev/null || ps -u "${uid:-$(whoami)}" -o pid=,tty=,comm= 2>/dev/null | awk '$2 != "?" && $2 != "??" && ($3 ~ /^(bash|zsh|fish|sh|dash|ash|ksh|nu|-bash|-zsh|-fish|-sh)$/) { a[NR]=$1 } END { for (i=NR; i>=1; i--) print a[i] }'); do
    if [ -r "/proc/$p/cwd" ]; then
      d=$(readlink "/proc/$p/cwd" 2>/dev/null)
      if [ -n "$d" ] && [ -d "$d" ]; then
        printf '%s\n' "$d"
        exit 0
      fi
    fi
  done
fi
if command -v lsof >/dev/null 2>&1; then
  p=$(ps -u "${uid:-$(whoami)}" -o pid=,tty=,comm= 2>/dev/null | awk '$2 != "??" && $2 != "?" && ($3 ~ /^-?(zsh|bash|fish|sh)$/) { last=$1 } END { print last }')
  if [ -n "$p" ]; then
    d=$(lsof -a -p "$p" -d cwd -Fn 2>/dev/null | sed -n 's/^n//p' | head -n 1)
    if [ -n "$d" ] && [ -d "$d" ]; then
      printf '%s\n' "$d"
      exit 0
    fi
  fi
fi
pwd`

// RemoteCWDProbeScript returns the POSIX shell snippet used for out-of-band working directory probing.
func RemoteCWDProbeScript() string {
	return remoteCWDProbeScript
}

// ProbeInteractiveCWD performs an out-of-band working directory probe on an active pooled SSH connection
// for serverID without injecting any escape sequences into interactive PTY streams.
func ProbeInteractiveCWD(ctx context.Context, pool *Pool, serverID string) (string, error) {
	if pool == nil {
		return "", ErrNotConnected
	}
	pc, ok := pool.ActiveClient(serverID)
	if !ok || !pc.IsAlive() {
		if pc != nil {
			pc.Release()
		}
		return "", fmt.Errorf("%w: %s", ErrNotConnected, strings.TrimSpace(serverID))
	}
	defer pc.Release()
	return ProbeInteractiveCWDOnClient(ctx, pc)
}

// ProbeInteractiveCWDOnClient queries the transport associated with a specific session.
func ProbeInteractiveCWDOnClient(ctx context.Context, pc *PooledClient) (string, error) {
	if !pc.IsAlive() {
		return "", ErrNotConnected
	}
	probeCtx, cancel := context.WithTimeout(ctx, 4*time.Second)
	defer cancel()
	cwd, err := runShortProbeCommand(probeCtx, pc.Client(), remoteCWDProbeScript)
	if err != nil {
		return "", err
	}
	line := strings.TrimSpace(strings.Split(cwd, "\n")[0])
	if line == "" {
		return "/", nil
	}
	return line, nil
}
