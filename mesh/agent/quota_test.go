package agent

import (
	"bytes"
	"math"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"sshmon/mesh/proto"
)

func TestQuotaWindowClampingAndConversion(t *testing.T) {
	if w := NewQuotaWindow(0, 0.5, nil); w != nil {
		t.Fatalf("expected nil for zero windowMinutes, got %+v", w)
	}
	if w := NewQuotaWindow(300, math.NaN(), nil); w != nil {
		t.Fatalf("expected nil for NaN fraction, got %+v", w)
	}
	if w := NewQuotaWindow(300, math.Inf(1), nil); w != nil {
		t.Fatalf("expected nil for +Inf fraction, got %+v", w)
	}
	if w := QuotaWindowFromUsedPercent(math.Inf(-1), 300, nil); w != nil {
		t.Fatalf("expected nil for -Inf usedPercent, got %+v", w)
	}

	negReset := int64(-100)
	w := QuotaWindowFromUsedPercent(38, FiveHourWindowMinutes, &negReset)
	if w == nil || w.RemainingPercent() != 62 || w.UsedPercent() != 38 || w.IsExhausted() || w.ResetAtUnixMs != nil {
		t.Fatalf("unexpected window: %+v", w)
	}

	over := QuotaWindowFromUsedPercent(140, FiveHourWindowMinutes, nil)
	if over == nil || over.RemainingFraction != 0 || over.RemainingPercent() != 0 || !over.IsExhausted() {
		t.Fatalf("expected clamped exhausted window, got %+v", over)
	}

	under := QuotaWindowFromUsedPercent(-15, WeeklyWindowMinutes, nil)
	if under == nil || under.RemainingFraction != 1 || under.RemainingPercent() != 100 || under.UsedPercent() != 0 {
		t.Fatalf("expected clamped full window, got %+v", under)
	}
}

func TestQuotaReadLatestCodexMissingAndEmpty(t *testing.T) {
	home := t.TempDir()
	snap, err := ReadLatestCodexQuota(home)
	if err != nil || snap != nil {
		t.Fatalf("expected (nil, nil) when sessions dir absent, got (%+v, %v)", snap, err)
	}

	sessDir := filepath.Join(home, "sessions", "2026", "12", "08")
	if err := os.MkdirAll(sessDir, 0o700); err != nil {
		t.Fatal(err)
	}
	logPath := filepath.Join(sessDir, "rollout-empty.jsonl")
	if err := os.WriteFile(logPath, []byte(`{"type":"event_msg","payload":{"type":"token_count","rate_limits":null}}`+"\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	snap, err = ReadLatestCodexQuota(home)
	if err != nil || snap != nil {
		t.Fatalf("expected (nil, nil) when only null rate_limits, got (%+v, %v)", snap, err)
	}
}

func TestQuotaReadLatestCodexBoundedTailAndSymlinkSafety(t *testing.T) {
	home := t.TempDir()
	outside := t.TempDir()
	secretFile := filepath.Join(outside, "evil.jsonl")
	secretLine := `{"timestamp":"2026-12-08T05:00:00Z","type":"event_msg","payload":{"type":"token_count","rate_limits":{"primary":{"used_percent":99,"window_minutes":300,"resets_at":1796700000}}}}` + "\n"
	if err := os.WriteFile(secretFile, []byte(secretLine), 0o600); err != nil {
		t.Fatal(err)
	}

	dayDir := filepath.Join(home, "sessions", "2026", "12", "08")
	if err := os.MkdirAll(dayDir, 0o700); err != nil {
		t.Fatal(err)
	}
	// Symlink inside sessions pointing outside codexHome must be ignored even if newest.
	if err := os.Symlink(secretFile, filepath.Join(dayDir, "rollout-symlink.jsonl")); err != nil {
		t.Fatal(err)
	}

	// Huge > 1 MiB rollout file: old record outside 256 KiB tail, new record inside tail,
	// plus trailing null rate_limits line that must be skipped cleanly.
	bigPath := filepath.Join(dayDir, "rollout-big.jsonl")
	var buf bytes.Buffer
	buf.WriteString(`{"timestamp":"2026-12-08T00:00:00Z","payload":{"rate_limits":{"primary":{"used_percent":95,"window_minutes":300}}}}` + "\n")
	padLine := `{"type":"event_msg","payload":{"type":"noop","pad":"` + strings.Repeat("x", 1024) + `"}}` + "\n"
	for buf.Len() < 600*1024 {
		buf.WriteString(padLine)
	}
	buf.WriteString(`{"timestamp":"2026-12-08T01:00:00Z","type":"event_msg","payload":{"type":"token_count","model":"gpt-5.2-codex","info":{"total_token_usage":{"input_tokens":40000,"output_tokens":10000,"total_tokens":50000},"model_context_window":200000},"rate_limits":{"primary":{"used_percent":38,"window_minutes":300,"resets_at":1796695200},"secondary":{"used_percent":22,"window_minutes":10080,"resets_at":1797200000000}}}}` + "\n")
	buf.WriteString(`{"timestamp":"2026-12-08T01:01:00Z","type":"event_msg","payload":{"type":"token_count","rate_limits":null}}` + "\n")
	if err := os.WriteFile(bigPath, buf.Bytes(), 0o600); err != nil {
		t.Fatal(err)
	}
	// Newer empty session file without rate_limits should fall back to rollout-big.jsonl.
	newestNoLimit := filepath.Join(dayDir, "rollout-newest.jsonl")
	if err := os.WriteFile(newestNoLimit, []byte(`{"type":"session_meta"}`+"\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	future := time.Now().Add(10 * time.Second)
	_ = os.Chtimes(newestNoLimit, future, future)

	snap, err := ReadLatestCodexQuota(home)
	if err != nil {
		t.Fatalf("ReadLatestCodexQuota error: %v", err)
	}
	if snap == nil {
		t.Fatal("expected non-nil Codex snapshot")
	}
	if snap.AgentKind != proto.AgentKindCodex || snap.Source != QuotaSourceLocalSessionLog {
		t.Fatalf("unexpected metadata: %+v", snap)
	}
	if snap.ModelName != "gpt-5.2-codex" {
		t.Fatalf("unexpected modelName: %q", snap.ModelName)
	}
	if snap.FiveHour == nil || snap.FiveHour.RemainingPercent() != 62 || snap.FiveHour.WindowMinutes != 300 {
		t.Fatalf("unexpected fiveHour: %+v", snap.FiveHour)
	}
	if snap.FiveHour.ResetAtUnixMs == nil || *snap.FiveHour.ResetAtUnixMs != 1796695200*1000 {
		t.Fatalf("expected seconds->ms normalization, got %v", snap.FiveHour.ResetAtUnixMs)
	}
	if snap.Weekly == nil || snap.Weekly.RemainingPercent() != 78 || snap.Weekly.WindowMinutes != 10080 {
		t.Fatalf("unexpected weekly: %+v", snap.Weekly)
	}
	if snap.Weekly.ResetAtUnixMs == nil || *snap.Weekly.ResetAtUnixMs != 1797200000000 {
		t.Fatalf("expected ms preserved, got %v", snap.Weekly.ResetAtUnixMs)
	}
	if snap.ContextUsedTokens == nil || *snap.ContextUsedTokens != 50000 ||
		snap.ContextLimitTokens == nil || *snap.ContextLimitTokens != 200000 ||
		snap.RemainingFraction == nil || math.Abs(*snap.RemainingFraction-0.75) > 0.0001 {
		t.Fatalf("unexpected context stats: used=%v limit=%v rem=%v", snap.ContextUsedTokens, snap.ContextLimitTokens, snap.RemainingFraction)
	}

	// Escaping sessions dir symlink itself must fail closed.
	escapeHome := t.TempDir()
	if err := os.Symlink(outside, filepath.Join(escapeHome, "sessions")); err != nil {
		t.Fatal(err)
	}
	if s, err := ReadLatestCodexQuota(escapeHome); err == nil || s != nil {
		t.Fatalf("expected error for escaping sessions symlink, got (%+v, %v)", s, err)
	}

	// Alternate payload.info.rate_limits layout.
	infoLine := []byte(`{"timestamp":"2026-12-08T02:00:00Z","payload":{"info":{"rate_limits":{"primary":{"used_percent":10},"secondary":{"remaining_percent":85}}}}}`)
	alt := ParseCodexQuotaJSONLLine(infoLine, 1000)
	if alt == nil || alt.FiveHour == nil || alt.FiveHour.RemainingPercent() != 90 || alt.Weekly == nil || alt.Weekly.RemainingPercent() != 85 {
		t.Fatalf("unexpected payload.info.rate_limits snap: %+v", alt)
	}
}

func TestQuotaParseClaudeHookPayload(t *testing.T) {
	raw := []byte(`{
		"model": {"id": "claude-opus-4-6", "display_name": "Claude Opus 4.6"},
		"context_window": {
			"total_input_tokens": 35000,
			"total_output_tokens": 5000,
			"context_window_size": 200000,
			"used_percentage": 20.0
		},
		"cost": {"total_cost_usd": 1.42},
		"rate_limits": {
			"five_hour": {"used_percentage": 38.0, "resets_at": 1796695200},
			"seven_day": {"remaining_percentage": 78.0, "resets_at": "2026-12-14T09:00:00Z"}
		},
		"updated_at_unix_ms": 1796690000000
	}`)
	snap, err := ParseClaudeHookQuota(raw)
	if err != nil || snap == nil {
		t.Fatalf("ParseClaudeHookQuota failed: snap=%+v err=%v", snap, err)
	}
	if snap.AgentKind != proto.AgentKindClaude || snap.Source != QuotaSourceOfficialHook || snap.ModelName != "Claude Opus 4.6" {
		t.Fatalf("unexpected header: %+v", snap)
	}
	if snap.ContextUsedTokens == nil || *snap.ContextUsedTokens != 40000 || snap.RemainingFraction == nil || math.Abs(*snap.RemainingFraction-0.80) > 0.0001 {
		t.Fatalf("unexpected context: %+v", snap)
	}
	if snap.SessionCostUSD == nil || math.Abs(*snap.SessionCostUSD-1.42) > 0.0001 {
		t.Fatalf("unexpected cost: %v", snap.SessionCostUSD)
	}
	if snap.FiveHour == nil || snap.FiveHour.RemainingPercent() != 62 || *snap.FiveHour.ResetAtUnixMs != 1796695200000 {
		t.Fatalf("unexpected fiveHour: %+v", snap.FiveHour)
	}
	wantWeeklyReset, _ := time.Parse(time.RFC3339, "2026-12-14T09:00:00Z")
	if snap.Weekly == nil || snap.Weekly.RemainingPercent() != 78 || *snap.Weekly.ResetAtUnixMs != wantWeeklyReset.UnixMilli() {
		t.Fatalf("unexpected weekly: %+v", snap.Weekly)
	}

	// Empty valid object yields (nil, nil) — zero fake numbers.
	if empty, err := ParseClaudeHookQuota([]byte(`{}`)); err != nil || empty != nil {
		t.Fatalf("expected (nil, nil) for empty object, got (%+v, %v)", empty, err)
	}
	// Oversized payload fails closed.
	oversized := bytes.Repeat([]byte(" "), MaxQuotaTextBytes+1)
	if _, err := ParseClaudeHookQuota(oversized); err == nil {
		t.Fatal("expected error for oversized hook payload")
	}
}

func TestQuotaParseTerminalTextParityAndPerformance(t *testing.T) {
	now := time.Date(2026, 12, 8, 12, 0, 0, 0, time.UTC)

	// 1. Claude Code /usage multi-line with ANSI & model sub-limit skipped.
	claudeUsage := "\x1b[1m│ Current session\x1b[0m\r\n" +
		"│ \x1b[32m████████░░░░░░\x1b[0m 38% used\r\n" +
		"│ Resets 4:00pm (UTC)\r\n\r\n" +
		"│ Current week (all models)\r\n" +
		"│ ████░░░░░░░░░░ 22% used\r\n" +
		"│ Resets Thu 9am (UTC)\r\n\r\n" +
		"│ Current week (Sonnet only)\r\n" +
		"│ ██████████████ 95% used\r\n"
	cSnap := ParseTerminalQuotaText("claude", claudeUsage, now)
	if cSnap == nil || cSnap.Source != QuotaSourceTerminalUsage {
		t.Fatalf("unexpected claude usage snap: %+v", cSnap)
	}
	if cSnap.FiveHour == nil || cSnap.FiveHour.RemainingPercent() != 62 {
		t.Fatalf("expected 5h 62%% remaining, got %+v", cSnap.FiveHour)
	}
	want4pm := time.Date(2026, 12, 8, 16, 0, 0, 0, time.UTC).UnixMilli()
	if cSnap.FiveHour.ResetAtUnixMs == nil || *cSnap.FiveHour.ResetAtUnixMs != want4pm {
		t.Fatalf("expected 4pm UTC (%d), got %v", want4pm, cSnap.FiveHour.ResetAtUnixMs)
	}
	wantThu9am := time.Date(2026, 12, 10, 9, 0, 0, 0, time.UTC).UnixMilli()
	if cSnap.Weekly == nil || cSnap.Weekly.RemainingPercent() != 78 || cSnap.Weekly.ResetAtUnixMs == nil || *cSnap.Weekly.ResetAtUnixMs != wantThu9am {
		t.Fatalf("expected weekly 78%% resetting Thu 9am UTC (%d), got %+v", wantThu9am, cSnap.Weekly)
	}

	// 2. Claude rate-limit banner with Asia/Shanghai timezone merges onto previous without wiping weekly.
	banner := "5-hour limit reached ∙ resets 4pm (Asia/Shanghai)"
	bSnap := ParseTerminalQuotaText("claude", banner, now)
	if bSnap == nil || bSnap.Source != QuotaSourceTerminalRateLimit || bSnap.FiveHour == nil || !bSnap.FiveHour.IsExhausted() || bSnap.Weekly != nil {
		t.Fatalf("unexpected banner snap: %+v", bSnap)
	}
	shLoc, err := time.LoadLocation("Asia/Shanghai")
	if err == nil {
		// 2026-12-08 12:00 UTC is 20:00 Asia/Shanghai, so next 4pm CST is 2026-12-09 16:00 CST = 08:00 UTC.
		wantCST := time.Date(2026, 12, 9, 16, 0, 0, 0, shLoc).UnixMilli()
		if bSnap.FiveHour.ResetAtUnixMs == nil || *bSnap.FiveHour.ResetAtUnixMs != wantCST {
			t.Fatalf("expected next 4pm Asia/Shanghai (%d), got %v", wantCST, bSnap.FiveHour.ResetAtUnixMs)
		}
	}
	merged := MergeQuotaSnapshot(cSnap, bSnap)
	if merged.FiveHour == nil || !merged.FiveHour.IsExhausted() || merged.Weekly == nil || merged.Weekly.RemainingPercent() != 78 {
		t.Fatalf("expected merge to keep weekly 78%% while setting 5h exhausted: %+v", merged)
	}

	// 3. Codex CLI /status + relative retry.
	codexStatus := "5h limit: [████████████░░░░] 62% left (resets 14:20)\nWeekly limit: [██████████████░░] 78% left (resets Dec 12)\n"
	xSnap := ParseTerminalQuotaText("codex", codexStatus, now)
	if xSnap == nil || xSnap.FiveHour == nil || xSnap.FiveHour.RemainingPercent() != 62 || xSnap.Weekly == nil || xSnap.Weekly.RemainingPercent() != 78 {
		t.Fatalf("unexpected codex status: %+v", xSnap)
	}
	want1420 := time.Date(2026, 12, 8, 14, 20, 0, 0, time.UTC).UnixMilli()
	wantDec12 := time.Date(2026, 12, 12, 0, 0, 0, 0, time.UTC).UnixMilli()
	if *xSnap.FiveHour.ResetAtUnixMs != want1420 || *xSnap.Weekly.ResetAtUnixMs != wantDec12 {
		t.Fatalf("unexpected codex resets: 5h=%v wk=%v", xSnap.FiveHour.ResetAtUnixMs, xSnap.Weekly.ResetAtUnixMs)
	}

	codexRetry := "You've hit your usage limit. Try again in 1h 23m."
	xr := ParseTerminalQuotaText("codex", codexRetry, now)
	if xr == nil || xr.FiveHour == nil || !xr.FiveHour.IsExhausted() || *xr.FiveHour.ResetAtUnixMs != now.Add(83*time.Minute).UnixMilli() {
		t.Fatalf("unexpected codex retry snap: %+v", xr)
	}

	// 4. Gemini / generic 429 leaves both windows nil (never guesses %).
	gSnap := ParseTerminalQuotaText("gemini", "Error 429: quota exceeded, retry after 90s", now)
	if gSnap == nil || gSnap.Source != QuotaSourceTerminalRateLimit || gSnap.FiveHour != nil || gSnap.Weekly != nil || gSnap.ExhaustedReason() != "rate_limit" {
		t.Fatalf("unexpected gemini 429 snap: %+v", gSnap)
	}
	if gSnap.RateLimitResetAtUnixMs == nil || *gSnap.RateLimitResetAtUnixMs != now.Add(90*time.Second).UnixMilli() {
		t.Fatalf("unexpected gemini retry reset: %v", gSnap.RateLimitResetAtUnixMs)
	}

	// 5. Normal prose returns nil (zero false positives).
	if noise := ParseTerminalQuotaText("claude", "Build completed: 100% tests passed. Please try again in 5 minutes if flaky.", now); noise != nil {
		t.Fatalf("expected nil on unrelated prose, got %+v", noise)
	}

	// 6. Huge adversarial input completes fast (bounded to 64 KiB, zero ReDoS).
	huge := strings.Repeat("\x1b[31mresets in (((((((((( 9999999999999999999999d ", 4096)
	start := time.Now()
	_ = ParseTerminalQuotaText("claude", huge, now)
	if elapsed := time.Since(start); elapsed > 200*time.Millisecond {
		t.Fatalf("parser took too long on adversarial input: %v", elapsed)
	}
}
