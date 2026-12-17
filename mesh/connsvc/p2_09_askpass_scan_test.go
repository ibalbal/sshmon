package connsvc

import (
	"bufio"
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"

	"sshmon/mesh/conn"
	"sshmon/mesh/connsvc/openssh"
	"sshmon/mesh/proto"
	"sshmon/mesh/ptyhost"
)

type fakeOpenSSHResolver struct{ exe string }

func (f fakeOpenSSHResolver) Executable() string { return f.exe }
func (f fakeOpenSSHResolver) Resolve(_ context.Context, host, _ string) (conn.SSHConfigResult, error) {
	return conn.SSHConfigResult{Hostname: host}, nil
}

func verifyP209RealAskpassLifecycle(t *testing.T, logBuf *p209LockedBuffer) {
	t.Helper()
	const askpassCanaryVal = "P209_CANARY_ASKPASS_REAL_5d4c"
	askCanary := []p209Canary{{label: "askpass.reply", tokens: []string{askpassCanaryVal}}}

	dir := t.TempDir()
	fakeSSH := filepath.Join(dir, "fake-ssh.sh")
	script := fmt.Sprintf("#!/bin/sh\necho \"TOKEN=${AIRTTY_HELPER_TOKEN}\"\ncat >/dev/null\necho \"Permission denied (%s)\" >&2\nexit 0\n", askpassCanaryVal)
	if err := os.WriteFile(fakeSSH, []byte(script), 0o700); err != nil {
		t.Fatal(err)
	}
	s := newHTTPContractService(t, Hooks{
		StateDir:      dir,
		Caps:          conn.PlatformCaps{OpenSSH: true},
		SSHConfig:     fakeOpenSSHResolver{exe: fakeSSH},
		Executable:    "/bin/sh",
		ControlSocket: filepath.Join(dir, "ctrl.sock"),
		PTYHost:       ptyhost.NewHost(),
	})
	_, sub := s.events.subscribe(eventCursor{})
	t.Cleanup(func() { s.events.disconnect(sub) })

	ctx, cancel := context.WithCancel(s.ctx)
	defer cancel()
	target := conn.ConnectionTarget{ServerID: "srv-ask", Host: "198.51.100.88", Port: 22, Username: "ops", AuthMethod: "password"}
	entry := &session{
		id: "p209-real-askpass", kind: conn.StreamKindExec, target: target,
		plan:        conn.RoutePlan{Target: target, Candidates: []conn.RouteStep{{Kind: proto.RouteDirect, Engine: proto.EngineOpenSSH}}},
		interactive: true, ctx: ctx, cancel: cancel,
	}
	installPullProvider(t, s, &providerFixture{Target: &conn.EndpointCredentials{Password: askpassCanaryVal}})
	attachOpenSSHBusiness(t, s, entry)
	s.mu.Lock()
	s.sessions[entry.id] = entry
	s.mu.Unlock()
	defer s.closeSession(entry.id)

	proc, err := s.launchOpenSSH(ctx, entry, "", openssh.Script, "")
	if err != nil {
		t.Fatalf("launchOpenSSH: %v", err)
	}
	line, err := bufio.NewReader(proc.Stdout()).ReadString('\n')
	if err != nil || !strings.HasPrefix(line, "TOKEN=") {
		t.Fatalf("read helper token from fake ssh stdout: %q err=%v", line, err)
	}
	helperToken := strings.TrimSpace(strings.TrimPrefix(line, "TOKEN="))

	askReq := httptest.NewRequest(http.MethodPost, openssh.InternalAskpassPath, bytes.NewReader([]byte(`{"prompt":"ops@198.51.100.88's password: "}`)))
	askReq.Header.Set("AirTTY-Protocol", proto.ControlProtocolVersion)
	askReq.Header.Set(openssh.HelperTokenHeader, helperToken)
	askReq.Header.Set("Content-Type", "application/json")
	askRec := httptest.NewRecorder()
	s.Handler().ServeHTTP(askRec, askReq)
	if askRec.Code != http.StatusOK {
		t.Fatalf("internal/askpass: HTTP %d %s", askRec.Code, askRec.Body)
	}
	askReply := decodeHTTPContract[openssh.AskpassReply](t, askRec.Body.Bytes())
	if askReply.Value != askpassCanaryVal {
		t.Fatal("internal/askpass reply value mismatch")
	}

	// Let real subprocess finish; production Wait() MUST sanitize stderr and auto-clear grant (NO manual grant.clearAuthAll!).
	_ = proc.Stdin().Close()
	stderrBytes, _ := io.ReadAll(proc.Stderr())
	_, _ = proc.Wait()

	if hits := scanP209RawBytes("askpass-stderr", "raw", stderrBytes, askCanary); len(hits) > 0 {
		t.Fatalf("askpass canary leaked in subprocess stderr: %v", hits)
	}
	if hits := scanP209Value("askpass-process", proc.Process, askCanary); len(hits) > 0 {
		t.Fatalf("askpass canary retained in openssh.Process after Wait(): %v", hits)
	}
	if hits := scanP209Value("askpass-grant-post-wait", proc.grant, askCanary); len(hits) > 0 {
		t.Fatalf("askpass canary retained in helperGrant after production Wait(): %v", hits)
	}
	if hits := scanP209Text("askpass-slog", logBuf.String(), askCanary); len(hits) > 0 {
		t.Fatalf("askpass canary leaked into slog: %v", hits)
	}
	for {
		select {
		case ev := <-sub.queue:
			if hits := scanP209SSE("askpass-sse:"+string(ev.kind), ev.kind, ev.data, askCanary); len(hits) > 0 {
				t.Fatalf("askpass canary leaked into SSE: %v", hits)
			}
		default:
			return
		}
	}
}

func scanAllP209Holders(s *Service, logBuf *p209LockedBuffer, phase string, c []p209Canary) ([]string, map[string]int) {
	var f []string
	mergedTypes := make(map[string]int)
	scanVal := func(name string, root any) {
		hits, stats := scanP209ValueWithStats(phase+":"+name, root, c)
		f = append(f, hits...)
		for k, v := range stats {
			mergedTypes[k] += v
		}
	}
	s.mu.Lock()
	ticketsCopy := make(map[string]*ticket, len(s.tickets))
	for k, v := range s.tickets {
		ticketsCopy[k] = v
	}
	sessionsCopy := make(map[string]*session, len(s.sessions))
	for k, v := range s.sessions {
		sessionsCopy[k] = v
	}
	helpersCopy := make(map[[32]byte]*helperGrant, len(s.helpers))
	for k, v := range s.helpers {
		helpersCopy[k] = v
	}
	s.mu.Unlock()
	scanVal("Service.tickets", ticketsCopy)
	scanVal("Service.sessions", sessionsCopy)
	scanVal("Service.helpers", helpersCopy)
	scanVal("Service.pool", s.pool)
	scanVal("Service.forwards", s.forwards)
	scanVal("Service.sshHost", s.sshHost)
	s.forwardRules.mu.Lock()
	fwCopy := make(map[string]*forwardServerState, len(s.forwardRules.servers))
	for k, v := range s.forwardRules.servers {
		fwCopy[k] = v
	}
	s.forwardRules.mu.Unlock()
	scanVal("Service.forwardRules", fwCopy)
	s.events.mu.Lock()
	replayCopy := s.events.replay
	evSessCopy := make(map[string]sessionEvents, len(s.events.sessions))
	for k, v := range s.events.sessions {
		evSessCopy[k] = v
	}
	evPTYsCopy := make(map[string]serviceEvent, len(s.events.ptys))
	for k, v := range s.events.ptys {
		evPTYsCopy[k] = v
	}
	s.events.mu.Unlock()
	scanVal("Service.events.replay", replayCopy)
	scanVal("Service.events.sessions", evSessCopy)
	scanVal("Service.events.ptys", evPTYsCopy)
	scanVal("Service.sshHost.List", s.sshHost.List(ptyhost.Caller{Local: true}))
	scanVal("Service.forwards.ListForwards", s.forwards.ListForwards("srv-pass"))
	if trustList, err := s.trust.List(); err == nil {
		scanVal("Service.trust.List", trustList)
	}
	f = append(f, scanP209Text(phase+":slog", logBuf.String(), c)...)
	return f, mergedTypes
}

func verifyP209PositiveControls(t *testing.T, canaries []p209Canary, targetPassCanary string, extCertBlob []byte) int {
	t.Helper()
	positiveDetected := 0
	for _, c := range canaries {
		payload, _ := json.Marshal(map[string]any{"sessionId": "s1", "state": "failed", "error": map[string]any{"code": "internal", "message": "leak " + c.tokens[0]}})
		if len(scanP209SSE("pos:"+c.label, conn.SSEEventState, payload, canaries)) == 0 {
			t.Fatalf("positive control missed JSON canary %s", c.label)
		}
		positiveDetected++
	}
	b64CertJSON, _ := json.Marshal(map[string]any{"sessionId": "s1", "state": "failed", "error": map[string]any{"code": "internal", "message": base64.StdEncoding.EncodeToString(extCertBlob)}})
	if len(scanP209SSE("pos:b64-cert-binary", conn.SSEEventState, b64CertJSON, canaries)) == 0 {
		t.Fatal("positive control missed base64-encoded certificate binary blob")
	}
	unknownNestedJSON, _ := json.Marshal(map[string]any{"sessionId": "s1", "state": "connected", "error": map[string]any{"code": "internal", "unknownNested": "x"}})
	if len(scanP209SSE("pos:unknown-nested", conn.SSEEventState, unknownNestedJSON, canaries)) == 0 {
		t.Fatal("positive control missed unknown nested JSON key in strict SSE schema")
	}
	if len(scanP209SSE("pos:malformed-json", conn.SSEEventState, []byte("{bad-json"), canaries)) == 0 {
		t.Fatal("positive control missed malformed JSON")
	}
	type atomicInner struct {
		hiddenStr   string
		hiddenBytes []byte
	}
	var atomicHolder struct {
		ptr atomic.Pointer[atomicInner]
	}
	atomicHolder.ptr.Store(&atomicInner{hiddenStr: targetPassCanary, hiddenBytes: extCertBlob})
	if len(scanP209Value("pos:atomic-holder", &atomicHolder, canaries)) < 2 {
		t.Fatal("positive control missed atomic.Pointer holder string/binary canary")
	}
	return positiveDetected
}
