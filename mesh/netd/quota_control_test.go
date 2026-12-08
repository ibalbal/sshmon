package netd

import (
	"bytes"
	"encoding/json"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"sshmon/mesh/agent"
	"sshmon/mesh/proto"
)

func TestQuotaControlRoutesAuthValidationAndBodyCap(t *testing.T) {
	d := newHandlerOnlyTestDaemon(t, http.NotFoundHandler())
	t.Cleanup(func() { d.resetQuotaStoreForTest() })
	d.controlToken = "quota-secret"
	d.controlRequireToken = true
	h := d.controlTokenMiddleware(d.ControlHandler())

	// Missing token -> 401.
	if rec := doRawControlRequest(t, h, "", http.MethodGet, "/v1/agent/quotas", nil); rec.Code != http.StatusUnauthorized {
		t.Fatalf("expected 401, got %d", rec.Code)
	}
	if rec := doRawControlRequest(t, h, "", http.MethodPost, "/v1/agent/quotas/report", []byte(`{}`)); rec.Code != http.StatusUnauthorized {
		t.Fatalf("expected 401, got %d", rec.Code)
	}

	// Wrong HTTP methods -> 405.
	if rec := doRawControlRequest(t, h, "quota-secret", http.MethodPost, "/v1/agent/quotas", nil); rec.Code != http.StatusMethodNotAllowed {
		t.Fatalf("expected 405, got %d", rec.Code)
	}
	if rec := doRawControlRequest(t, h, "quota-secret", http.MethodGet, "/v1/agent/quotas/report", nil); rec.Code != http.StatusMethodNotAllowed {
		t.Fatalf("expected 405, got %d", rec.Code)
	}

	// Bad query params -> 400.
	for _, u := range []string{
		"/v1/agent/quotas?nodeId=bad/slash",
		"/v1/agent/quotas?nodeId=a..b",
		"/v1/agent/quotas?refresh=maybe",
	} {
		if rec := doRawControlRequest(t, h, "quota-secret", http.MethodGet, u, nil); rec.Code != http.StatusBadRequest {
			t.Fatalf("expected 400 for %s, got %d: %s", u, rec.Code, rec.Body.String())
		}
	}

	// Oversized body (> 64 KiB) -> 413 fail-closed.
	big := append([]byte(`{"format":"terminal_text","agentKind":"claude","text":"`), bytes.Repeat([]byte("a"), maxQuotaRequestBodyBytes+32)...)
	big = append(big, []byte(`"}`)...)
	if rec := doRawControlRequest(t, h, "quota-secret", http.MethodPost, "/v1/agent/quotas/report", big); rec.Code != http.StatusRequestEntityTooLarge {
		t.Fatalf("expected 413 for oversized body, got %d: %s", rec.Code, rec.Body.String())
	}

	// Unknown format, unknown field, invalid window -> 400.
	for _, bad := range []string{
		`{"format":"bogus"}`,
		`{"agentKind":"claude","unknownKey":1}`,
		`{"agentKind":"claude","fiveHour":{"windowMinutes":0,"remainingFraction":0.5}}`,
		`{"agentKind":"none"}`,
		`{"agentKind":"claude"} {"trailing":true}`,
	} {
		if rec := doRawControlRequest(t, h, "quota-secret", http.MethodPost, "/v1/agent/quotas/report", []byte(bad)); rec.Code != http.StatusBadRequest {
			t.Fatalf("expected 400 for %s, got %d: %s", bad, rec.Code, rec.Body.String())
		}
	}

	// Empty state returns [] (zero fake data).
	rec := doRawControlRequest(t, h, "quota-secret", http.MethodGet, "/v1/agent/quotas", nil)
	if rec.Code != http.StatusOK || !strings.Contains(rec.Body.String(), `"quotas":[]`) {
		t.Fatalf("expected empty quotas array, got %d: %s", rec.Code, rec.Body.String())
	}
}

func TestQuotaControlReportMergePersistenceAndCodexRefreshThrottle(t *testing.T) {
	d := newHandlerOnlyTestDaemon(t, http.NotFoundHandler())
	t.Cleanup(func() { d.resetQuotaStoreForTest() })
	d.cfg.SandboxInProcess = false
	d.controlToken = "q-tok"
	d.controlRequireToken = true

	var clockMu sync.Mutex
	curTime := time.Date(2026, 12, 8, 12, 0, 0, 0, time.UTC)
	d.setQuotaNowFuncForTest(func() time.Time {
		clockMu.Lock()
		defer clockMu.Unlock()
		return curTime
	})

	codexHome := t.TempDir()
	dayDir := filepath.Join(codexHome, "sessions", "2026", "12", "08")
	if err := os.MkdirAll(dayDir, 0o700); err != nil {
		t.Fatal(err)
	}
	codexFile := filepath.Join(dayDir, "rollout-1.jsonl")
	writeCodex := func(used5h int, ts string) {
		line := `{"timestamp":"` + ts + `","type":"event_msg","payload":{"type":"token_count","rate_limits":{"primary":{"used_percent":` +
			jsonNumber(used5h) + `,"window_minutes":300,"resets_at":1796745600},"secondary":{"used_percent":22,"window_minutes":10080,"resets_at":1797200000}}}}` + "\n"
		if err := os.WriteFile(codexFile, []byte(line), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	writeCodex(38, "2026-12-08T11:55:00Z")
	d.setQuotaCodexHomeForTest(codexHome)
	h := d.controlTokenMiddleware(d.ControlHandler())

	// 1. Initial GET reads local Codex JSONL (62% remaining 5h, 78% remaining weekly).
	rec := doRawControlRequest(t, h, "q-tok", http.MethodGet, "/v1/agent/quotas", nil)
	if rec.Code != http.StatusOK {
		t.Fatalf("GET failed: %d %s", rec.Code, rec.Body.String())
	}
	var resp agentQuotasResponse
	if err := json.Unmarshal(rec.Body.Bytes(), &resp); err != nil {
		t.Fatal(err)
	}
	if len(resp.Quotas) != 1 || resp.Quotas[0].AgentKind != proto.AgentKindCodex || resp.Quotas[0].FiveHour.RemainingPercent() != 62 {
		t.Fatalf("unexpected initial codex quota: %+v", resp.Quotas)
	}

	// 2. Update JSONL within 15s throttle window -> plain GET stays cached, refresh=1 picks up update.
	writeCodex(55, "2026-12-08T12:00:05Z")
	clockMu.Lock()
	curTime = curTime.Add(5 * time.Second)
	clockMu.Unlock()
	rec = doRawControlRequest(t, h, "q-tok", http.MethodGet, "/v1/agent/quotas", nil)
	_ = json.Unmarshal(rec.Body.Bytes(), &resp)
	if resp.Quotas[0].FiveHour.RemainingPercent() != 62 {
		t.Fatalf("expected throttled cached 62%%, got %d%%", resp.Quotas[0].FiveHour.RemainingPercent())
	}
	rec = doRawControlRequest(t, h, "q-tok", http.MethodGet, "/v1/agent/quotas?refresh=1", nil)
	_ = json.Unmarshal(rec.Body.Bytes(), &resp)
	if resp.Quotas[0].FiveHour.RemainingPercent() != 45 {
		t.Fatalf("expected refreshed 45%%, got %d%%", resp.Quotas[0].FiveHour.RemainingPercent())
	}

	// 3. POST claude_hook with both windows, then POST terminal_text 5h exhaustion -> weekly preserved!
	hookBody := []byte(`{
		"format":"claude_hook",
		"nodeId":"local",
		"payload":{
			"model":{"display_name":"Claude Sonnet 4.6"},
			"cost":{"total_cost_usd":0.85},
			"rate_limits":{
				"five_hour":{"used_percentage":25,"resets_at":1796745600},
				"seven_day":{"used_percentage":20,"resets_at":1797200000}
			}
		}
	}`)
	rec = doRawControlRequest(t, h, "q-tok", http.MethodPost, "/v1/agent/quotas/report", hookBody)
	if rec.Code != http.StatusOK {
		t.Fatalf("claude_hook report failed: %d %s", rec.Code, rec.Body.String())
	}
	bannerBody := []byte(`{"format":"terminal_text","agentKind":"claude","nodeId":"local","text":"5-hour limit reached ∙ resets 4pm (UTC)"}`)
	rec = doRawControlRequest(t, h, "q-tok", http.MethodPost, "/v1/agent/quotas/report", bannerBody)
	if rec.Code != http.StatusOK {
		t.Fatalf("terminal_text report failed: %d %s", rec.Code, rec.Body.String())
	}
	var repResp agentQuotaReportResponse
	if err := json.Unmarshal(rec.Body.Bytes(), &repResp); err != nil || !repResp.Updated || repResp.Snapshot == nil {
		t.Fatalf("unexpected report response: %+v err=%v", repResp, err)
	}
	if !repResp.Snapshot.FiveHour.IsExhausted() || repResp.Snapshot.Weekly == nil || repResp.Snapshot.Weekly.RemainingPercent() != 80 {
		t.Fatalf("expected 5h exhausted + weekly 80%% preserved, got %+v", repResp.Snapshot)
	}

	// 4. Remote node canonical snapshot + nodeId filtering.
	remoteBody := []byte(`{"agentKind":"codex","nodeId":"gpu-box-1","source":"remote_session_log","fiveHour":{"windowMinutes":300,"remainingFraction":0.91}}`)
	rec = doRawControlRequest(t, h, "q-tok", http.MethodPost, "/v1/agent/quotas/report", remoteBody)
	if rec.Code != http.StatusOK {
		t.Fatalf("remote snapshot report failed: %d %s", rec.Code, rec.Body.String())
	}
	rec = doRawControlRequest(t, h, "q-tok", http.MethodGet, "/v1/agent/quotas?nodeId=gpu-box-1", nil)
	_ = json.Unmarshal(rec.Body.Bytes(), &resp)
	if len(resp.Quotas) != 1 || resp.Quotas[0].NodeID != "gpu-box-1" || resp.Quotas[0].FiveHour.RemainingPercent() != 91 {
		t.Fatalf("unexpected filtered quotas: %+v", resp.Quotas)
	}

	// 5. Verify 0600 atomic persistence survives store reload.
	persistedPath := filepath.Join(d.cfg.StateDir, quotaStateFileName)
	st, err := os.Stat(persistedPath)
	if err != nil {
		t.Fatalf("expected persisted file: %v", err)
	}
	if perm := st.Mode().Perm(); perm != 0o600 {
		t.Fatalf("expected 0600 perms, got %o", perm)
	}
	d.resetQuotaStoreForTest()
	d.setQuotaCodexHomeForTest(t.TempDir()) // empty codex dir so only persisted state answers
	rec = doRawControlRequest(t, h, "q-tok", http.MethodGet, "/v1/agent/quotas", nil)
	_ = json.Unmarshal(rec.Body.Bytes(), &resp)
	if len(resp.Quotas) != 3 {
		t.Fatalf("expected 3 reloaded persisted snapshots, got %d: %+v", len(resp.Quotas), resp.Quotas)
	}

	// 6. Fresher terminal rate-limit on Codex is NOT overwritten by older JSONL on refresh=1.
	codexLimit := []byte(`{"format":"terminal_text","agentKind":"codex","nodeId":"local","text":"You've hit your usage limit. Try again in 42 minutes."}`)
	rec = doRawControlRequest(t, h, "q-tok", http.MethodPost, "/v1/agent/quotas/report", codexLimit)
	if rec.Code != http.StatusOK {
		t.Fatalf("codex limit report failed: %d %s", rec.Code, rec.Body.String())
	}
	d.setQuotaCodexHomeForTest(codexHome) // points back at 12:00:05Z (older than? advance clock earlier -> write older file)
	writeCodex(20, "2026-12-08T11:50:00Z")
	rec = doRawControlRequest(t, h, "q-tok", http.MethodGet, "/v1/agent/quotas?nodeId=local&refresh=1", nil)
	_ = json.Unmarshal(rec.Body.Bytes(), &resp)
	for _, q := range resp.Quotas {
		if q.AgentKind == proto.AgentKindCodex {
			if q.Source != agent.QuotaSourceTerminalRateLimit || q.FiveHour == nil || !q.FiveHour.IsExhausted() {
				t.Fatalf("expected fresher terminal rate-limit preserved over older JSONL, got %+v", q)
			}
		}
	}

	// 7. Non-quota terminal noise returns updated=false without creating bogus snapshot.
	noiseBody := []byte(`{"format":"terminal_text","agentKind":"gemini","nodeId":"local","text":"all tests passed!"}`)
	rec = doRawControlRequest(t, h, "q-tok", http.MethodPost, "/v1/agent/quotas/report", noiseBody)
	if rec.Code != http.StatusOK {
		t.Fatalf("noise report failed: %d", rec.Code)
	}
	var noiseResp agentQuotaReportResponse
	_ = json.Unmarshal(rec.Body.Bytes(), &noiseResp)
	if !noiseResp.OK || noiseResp.Updated || noiseResp.Snapshot != nil {
		t.Fatalf("expected updated=false for noise, got %+v", noiseResp)
	}
}

func TestQuotaControlSandboxSkipsHostCodexReadAndCleansUpOnClose(t *testing.T) {
	d := newHandlerOnlyTestDaemon(t, http.NotFoundHandler())
	d.cfg.SandboxInProcess = true
	codexHome := t.TempDir()
	dayDir := filepath.Join(codexHome, "sessions", "2026", "12", "08")
	_ = os.MkdirAll(dayDir, 0o700)
	_ = os.WriteFile(filepath.Join(dayDir, "rollout.jsonl"),
		[]byte(`{"payload":{"rate_limits":{"primary":{"used_percent":10,"window_minutes":300}}}}`+"\n"), 0o600)
	d.setQuotaCodexHomeForTest(codexHome)

	rec := doRawControlRequest(t, d.ControlHandler(), "", http.MethodGet, "/v1/agent/quotas?refresh=1", nil)
	if rec.Code != http.StatusOK || !strings.Contains(rec.Body.String(), `"quotas":[]`) {
		t.Fatalf("expected host Codex read skipped in SandboxInProcess mode, got %d: %s", rec.Code, rec.Body.String())
	}

	_ = d.Close()
	deadline := time.Now().Add(time.Second)
	for time.Now().Before(deadline) {
		quotaStoresMu.Lock()
		_, exists := quotaStores[d]
		quotaStoresMu.Unlock()
		if !exists {
			return
		}
		time.Sleep(5 * time.Millisecond)
	}
	t.Fatal("expected daemon quota store cleaned up after Daemon.Close()")
}

func TestQuotaControlConcurrentAccessNoRace(t *testing.T) {
	d := newHandlerOnlyTestDaemon(t, http.NotFoundHandler())
	t.Cleanup(func() { d.resetQuotaStoreForTest() })
	d.cfg.SandboxInProcess = false
	d.setQuotaCodexHomeForTest(t.TempDir())
	h := d.ControlHandler()

	var wg sync.WaitGroup
	for i := 0; i < 8; i++ {
		wg.Add(2)
		go func() {
			defer wg.Done()
			for j := 0; j < 10; j++ {
				_ = doRawControlRequest(t, h, "", http.MethodPost, "/v1/agent/quotas/report",
					[]byte(`{"agentKind":"claude","fiveHour":{"windowMinutes":300,"remainingFraction":0.62}}`))
			}
		}()
		go func() {
			defer wg.Done()
			for j := 0; j < 10; j++ {
				_ = doRawControlRequest(t, h, "", http.MethodGet, "/v1/agent/quotas?refresh=1", nil)
			}
		}()
	}
	wg.Wait()
}

func TestQuotaControlAcceptsAllFiveEngines(t *testing.T) {
	d := newHandlerOnlyTestDaemon(t, http.NotFoundHandler())
	t.Cleanup(func() { d.resetQuotaStoreForTest() })
	d.cfg.SandboxInProcess = false
	d.setQuotaCodexHomeForTest(t.TempDir())
	h := d.ControlHandler()

	engines := []string{"claude", "codex", "gemini", "agy", "opencode"}
	for _, eng := range engines {
		body := `{"format":"terminal_text","agentKind":"` + eng + `","nodeId":"local","text":"Error 429: quota exceeded, retry after 90s"}`
		rec := doRawControlRequest(t, h, "", http.MethodPost, "/v1/agent/quotas/report", []byte(body))
		if rec.Code != http.StatusOK {
			t.Fatalf("POST quota report for %s failed: %d (%s)", eng, rec.Code, rec.Body.String())
		}
		var resp agentQuotaReportResponse
		if err := json.Unmarshal(rec.Body.Bytes(), &resp); err != nil || !resp.OK || !resp.Updated || resp.Snapshot == nil || string(resp.Snapshot.AgentKind) != eng {
			t.Fatalf("unexpected quota response for %s: %+v err=%v", eng, resp, err)
		}
	}

	listRec := doRawControlRequest(t, h, "", http.MethodGet, "/v1/agent/quotas?nodeId=local", nil)
	if listRec.Code != http.StatusOK {
		t.Fatalf("GET quotas failed: %d (%s)", listRec.Code, listRec.Body.String())
	}
	var listResp agentQuotasResponse
	if err := json.Unmarshal(listRec.Body.Bytes(), &listResp); err != nil {
		t.Fatal(err)
	}
	if len(listResp.Quotas) != len(engines) {
		t.Fatalf("got %d stored engine quotas, want %d", len(listResp.Quotas), len(engines))
	}
}

func jsonNumber(n int) string {
	b, _ := json.Marshal(n)
	return string(b)
}
