package ptyhost

import (
	"context"
	"os"
	"path/filepath"
	"sshmon/mesh/internal/testkit"
	"strings"
	"testing"
	"time"

	"sshmon/mesh/proto"
)

func TestEnvSanitizationAndPTYCtrlTenantIsolation(t *testing.T) {
	// 1. Forbidden & malformed env keys rejected.
	badKeys := []string{
		"DYLD_INSERT_LIBRARIES",
		"DYLD_LIBRARY_PATH",
		"dyld_framework_path",
		"LD_PRELOAD",
		"LD_LIBRARY_PATH",
		"ld_audit",
		"BASH_ENV",
		"ENV",
		"IFS",
		"BASH_FUNC_evil",
		"PATH",
		"NODE_OPTIONS",
		"PYTHONPATH",
		"GIT_SSH_COMMAND",
		"COMSPEC",
		"BAD=KEY",
		"BAD\x00KEY",
		"123DIGIT",
		"",
		"HAS SPACE",
	}
	for _, k := range badKeys {
		if _, err := sanitizePTYEnvOverrides(map[string]string{k: "/tmp/evil.so"}); err == nil {
			t.Fatalf("expected env key %q to be rejected", k)
		}
	}
	if _, err := sanitizePTYEnvOverrides(map[string]string{"SAFE_KEY": "abc\x00def"}); err == nil {
		t.Fatal("expected NUL byte in env value to be rejected")
	}

	// 2. Safe overrides sorted deterministically + N10 proxy preservation + UTF-8 locale setup.
	overrides, err := sanitizePTYEnvOverrides(map[string]string{
		"Z_VAR":             "last",
		"AIRTTY_SESSION_ID": "mpty-123",
		"LANG":              "C", // must NOT downgrade inherited UTF-8 LANG
		"LC_ALL":            "C", // must NOT downgrade UTF-8 locale
	})
	if err != nil {
		t.Fatalf("unexpected error on safe overrides: %v", err)
	}
	if len(overrides) != 4 || overrides[0].key != "AIRTTY_SESSION_ID" || overrides[3].key != "Z_VAR" {
		t.Fatalf("expected sorted overrides, got %+v", overrides)
	}

	baseEnv := []string{
		"HOME=/Users/alice",
		"LANG=en_US.UTF-8",
		"LC_ALL=C",
		"HTTP_PROXY=http://127.0.0.1:7890",
		"HTTPS_PROXY=http://127.0.0.1:7890",
		"NO_PROXY=localhost,127.0.0.1",
		"http_proxy=http://127.0.0.1:7890",
		"TERM=dumb",
	}
	merged := mergeUnixPTYEnv(baseEnv, "xterm-256color", overrides, func() string { return "C.UTF-8" })
	envMap := make(map[string]string, len(merged))
	for _, kv := range merged {
		k, v, ok := strings.Cut(kv, "=")
		if ok {
			envMap[k] = v
		}
	}
	if envMap["HTTP_PROXY"] != "http://127.0.0.1:7890" || envMap["HTTPS_PROXY"] != "http://127.0.0.1:7890" ||
		envMap["NO_PROXY"] != "localhost,127.0.0.1" || envMap["http_proxy"] != "http://127.0.0.1:7890" {
		t.Fatalf("N10 violated: inherited proxy env altered: %+v", envMap)
	}
	if envMap["LANG"] != "en_US.UTF-8" {
		t.Fatalf("expected inherited UTF-8 LANG preserved, got %q", envMap["LANG"])
	}
	if _, hasLCAll := envMap["LC_ALL"]; hasLCAll {
		t.Fatalf("expected non-UTF8 LC_ALL=C stripped, got %q", envMap["LC_ALL"])
	}
	if envMap["TERM"] != "xterm-256color" || envMap["COLORTERM"] != "truecolor" || envMap["AIRTTY_SESSION_ID"] != "mpty-123" {
		t.Fatalf("unexpected merged core env: %+v", envMap)
	}

	// Fallback UTF-8 locale applies when inherited LANG is non-UTF-8.
	mergedFallback := mergeUnixPTYEnv([]string{"LANG=C"}, "xterm-256color", nil, func() string { return "C.UTF-8" })
	if !strings.Contains(strings.Join(mergedFallback, "\n"), "LANG=C.UTF-8") {
		t.Fatalf("expected fallback UTF-8 LANG, got %v", mergedFallback)
	}

	// Explicit proxy override in spec is honored when requested.
	proxyOverrides, err := sanitizePTYEnvOverrides(map[string]string{"HTTP_PROXY": "http://10.0.0.2:8080"})
	if err != nil {
		t.Fatalf("explicit HTTP_PROXY override: %v", err)
	}
	mergedProxy := mergeUnixPTYEnv(baseEnv, "xterm-256color", proxyOverrides, nil)
	foundProxy := ""
	for _, kv := range mergedProxy {
		if strings.HasPrefix(kv, "HTTP_PROXY=") {
			foundProxy = kv
		}
	}
	if foundProxy != "HTTP_PROXY=http://10.0.0.2:8080" {
		t.Fatalf("expected explicit HTTP_PROXY override, got %q", foundProxy)
	}

	// 3. Cwd and Command validation.
	validDir := t.TempDir()
	wantDir, err := filepath.EvalSymlinks(validDir)
	if err != nil {
		t.Fatalf("EvalSymlinks: %v", err)
	}
	regFile := filepath.Join(validDir, "file.txt")
	if err := os.WriteFile(regFile, []byte("x"), 0o600); err != nil {
		t.Fatalf("WriteFile: %v", err)
	}
	if got, err := validatePTYCwd(validDir); err != nil || got != wantDir {
		t.Fatalf("valid cwd rejected: got=%q want=%q err=%v", got, wantDir, err)
	}
	if _, err := validatePTYCwd("relative/dir"); err == nil {
		t.Fatal("expected relative cwd rejected")
	}
	if _, err := validatePTYCwd(filepath.Join(validDir, "does-not-exist")); err == nil {
		t.Fatal("expected missing cwd rejected")
	}
	if _, err := validatePTYCwd(regFile); err == nil {
		t.Fatal("expected file-as-cwd rejected")
	}
	if _, _, err := validatePTYCommand("", []string{"-c", "id"}); err == nil {
		t.Fatal("expected args without command rejected")
	}
	if _, _, err := validatePTYCommand("/bin/sh\necho hi", nil); err == nil {
		t.Fatal("expected newline in command rejected")
	}
	if _, _, err := validatePTYCommand("/bin/sh\recho hi", nil); err == nil {
		t.Fatal("expected carriage return in command rejected")
	}

	// 4. PEER_PTY_CTRL tenant isolation & CRUD.
	mgr, specMu, _, specs := newStubPTYManager(defaultPTYRingCapacity)
	defer mgr.CloseAll()

	alice1 := Caller{Pub: testkit.MustGenTestPubKey(t), UserID: "user-alice", NodeID: "n-a1", DeviceName: "Alice Mac"}
	alice2 := Caller{Pub: testkit.MustGenTestPubKey(t), UserID: "user-alice", NodeID: "n-a2", DeviceName: "Alice iPhone"}
	bob := Caller{Pub: testkit.MustGenTestPubKey(t), UserID: "user-bob", NodeID: "n-b1", DeviceName: "Bob Mac"}
	guest1a := Caller{Pub: testkit.MustGenTestPubKey(t), UserID: "user-g1", NodeID: "n-g1a", GrantID: "grant-1", IsGuest: true}
	guest1b := Caller{Pub: testkit.MustGenTestPubKey(t), UserID: "user-g1", NodeID: "n-g1b", GrantID: "grant-1", IsGuest: true}
	guest2 := Caller{Pub: testkit.MustGenTestPubKey(t), UserID: "user-g2", NodeID: "n-g2", GrantID: "grant-2", IsGuest: true}

	// Forbidden env rejected by create_session.
	badResp := mgr.HandleCtrlRequest(alice1, proto.PTYCtrlRequest{
		Action:    proto.PTYCtrlCreateSession,
		SessionID: "bad-env",
		Env:       map[string]string{"DYLD_INSERT_LIBRARIES": "/tmp/x.dylib"},
	})
	if badResp.OK || !strings.Contains(badResp.Error, "forbidden") {
		t.Fatalf("expected forbidden env rejection, got %+v", badResp)
	}

	// Alice device 1 creates agent session with custom cwd/command/args/env.
	crAlice := mgr.HandleCtrlRequest(alice1, proto.PTYCtrlRequest{
		Action:    proto.PTYCtrlCreateSession,
		SessionID: "alice-agent",
		Cols:      160,
		Rows:      48,
		Cwd:       validDir,
		Command:   "/bin/sh",
		Args:      []string{"-c", "echo ok"},
		Env:       map[string]string{"AIRTTY_SESSION_ID": "alice-agent"},
		Labels:    map[string]string{"agentKind": "claude", "workspaceId": "ws-1"},
	})
	if !crAlice.OK || crAlice.Session == nil || crAlice.Session.RingCapacityBytes != 2*1024*1024 || crAlice.Session.Cwd != wantDir {
		t.Fatalf("unexpected alice create_session resp: %+v", crAlice)
	}
	specMu.Lock()
	if len(*specs) != 1 || (*specs)[0].Command != "/bin/sh" || (*specs)[0].Cwd != wantDir {
		specMu.Unlock()
		t.Fatalf("unexpected recorded launch spec: %+v", *specs)
	}
	specMu.Unlock()

	// Guest 1 creates grant-scoped session.
	crGuest := mgr.HandleCtrlRequest(guest1a, proto.PTYCtrlRequest{
		Action:    proto.PTYCtrlCreateSession,
		SessionID: "guest-shell",
	})
	if !crGuest.OK || crGuest.Session == nil || crGuest.Session.ShareScope != proto.PTYShareScopeGrant {
		t.Fatalf("unexpected guest create_session resp: %+v", crGuest)
	}

	// Tenant isolation on list_sessions:
	aliceList := mgr.HandleCtrlRequest(alice2, proto.PTYCtrlRequest{Action: proto.PTYCtrlListSessions})
	if !aliceList.OK || len(aliceList.Sessions) != 1 || aliceList.Sessions[0].SessionID != "alice-agent" {
		t.Fatalf("alice2 list_sessions leak/mismatch: %+v", aliceList)
	}
	bobList := mgr.HandleCtrlRequest(bob, proto.PTYCtrlRequest{Action: proto.PTYCtrlListSessions})
	if !bobList.OK || len(bobList.Sessions) != 0 {
		t.Fatalf("bob must see 0 sessions, got %+v", bobList)
	}
	guest1List := mgr.HandleCtrlRequest(guest1b, proto.PTYCtrlRequest{Action: proto.PTYCtrlListSessions})
	if !guest1List.OK || len(guest1List.Sessions) != 1 || guest1List.Sessions[0].SessionID != "guest-shell" {
		t.Fatalf("guest1b list_sessions mismatch: %+v", guest1List)
	}
	guest2List := mgr.HandleCtrlRequest(guest2, proto.PTYCtrlRequest{Action: proto.PTYCtrlListSessions})
	if !guest2List.OK || len(guest2List.Sessions) != 0 {
		t.Fatalf("guest2 must see 0 sessions, got %+v", guest2List)
	}

	// Cross-tenant inspect/terminate rejected.
	if r := mgr.HandleCtrlRequest(bob, proto.PTYCtrlRequest{Action: proto.PTYCtrlInspectSession, SessionID: "alice-agent"}); r.OK {
		t.Fatal("bob inspected alice session")
	}
	if r := mgr.HandleCtrlRequest(bob, proto.PTYCtrlRequest{Action: proto.PTYCtrlTerminateSession, SessionID: "alice-agent"}); r.OK {
		t.Fatal("bob terminated alice session")
	}
	if r := mgr.HandleCtrlRequest(guest2, proto.PTYCtrlRequest{Action: proto.PTYCtrlTerminateSession, SessionID: "guest-shell"}); r.OK {
		t.Fatal("guest2 terminated guest1 session")
	}

	// Same-grant second device cannot terminate while guest1a actively holds controller.
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	gSess := mgr.Lookup("guest-shell")
	gCli := attachTestClient(t, ctx, gSess, guest1a, proto.StreamOpenRequest{Kind: proto.StreamPeerPTY, SessionID: "guest-shell"}, true)
	if r := mgr.HandleCtrlRequest(guest1b, proto.PTYCtrlRequest{Action: proto.PTYCtrlTerminateSession, SessionID: "guest-shell"}); r.OK {
		t.Fatal("expected non-controller guest device denied terminate while controller active")
	}
	_ = gCli.fw.WriteDetach()
	<-gCli.done
	_ = gCli.conn.Close()
	if r := mgr.HandleCtrlRequest(guest1b, proto.PTYCtrlRequest{Action: proto.PTYCtrlTerminateSession, SessionID: "guest-shell"}); !r.OK {
		t.Fatalf("expected same-grant terminate after controller detach, got %+v", r)
	}

	// Same-account owner device 2 can inspect and terminate alice-agent.
	if r := mgr.HandleCtrlRequest(alice2, proto.PTYCtrlRequest{Action: proto.PTYCtrlInspectSession, SessionID: "alice-agent"}); !r.OK || r.Session.SessionID != "alice-agent" {
		t.Fatalf("alice2 inspect failed: %+v", r)
	}
	if r := mgr.HandleCtrlRequest(alice2, proto.PTYCtrlRequest{Action: proto.PTYCtrlTerminateSession, SessionID: "alice-agent"}); !r.OK {
		t.Fatalf("alice2 terminate failed: %+v", r)
	}
	if mgr.ActiveCount() != 0 {
		t.Fatalf("expected 0 active sessions after terminate, got %d", mgr.ActiveCount())
	}
}

func TestEnvSanitizationPSModulePathAndWindowsCaseDedup(t *testing.T) {
	for _, k := range []string{"PSMODULEPATH", "PSModulePath", "psmodulepath"} {
		if _, err := sanitizePTYEnvOverrides(map[string]string{k: `C:\evil`}); err == nil {
			t.Fatalf("expected %q to be blocked", k)
		}
	}

	overrides, err := sanitizePTYEnvOverrides(map[string]string{
		"FOO": "upper",
		"foo": "lower",
		"Bar": "one",
	})
	if err != nil {
		t.Fatalf("sanitizePTYEnvOverrides: %v", err)
	}
	base := []string{
		"HTTP_PROXY=http://127.0.0.1:7890",
		"Foo=inherited",
		"TERM=vt100",
	}
	merged := mergeWindowsPTYEnv(base, "xterm-256color", overrides)
	fooCount := 0
	fooVal := ""
	proxyVal := ""
	for _, kv := range merged {
		k, v, ok := strings.Cut(kv, "=")
		if !ok {
			continue
		}
		if strings.EqualFold(k, "FOO") {
			fooCount++
			fooVal = v
		}
		if strings.EqualFold(k, "HTTP_PROXY") {
			proxyVal = v
		}
	}
	if fooCount != 1 || fooVal != "lower" {
		t.Fatalf("expected exactly 1 case-deduplicated FOO='lower', got count=%d val=%q merged=%v", fooCount, fooVal, merged)
	}
	if proxyVal != "http://127.0.0.1:7890" {
		t.Fatalf("expected inherited Windows HTTP_PROXY untouched, got %q", proxyVal)
	}

	// Whitespace-only userID/grantID treated as empty (pubkey fallback, never matches another pubkey).
	mgr, _, _, _ := newStubPTYManager(4096)
	defer mgr.CloseAll()
	p1 := testkit.MustGenTestPubKey(t)
	p2 := testkit.MustGenTestPubKey(t)
	if _, _, err := mgr.GetOrCreate("ws-uid", Caller{Pub: p1, UserID: "   "}, CreateOptions{}); err != nil {
		t.Fatalf("create ws-uid: %v", err)
	}
	if _, _, err := mgr.GetOrCreate("ws-uid", Caller{Pub: p2, UserID: "   "}, CreateOptions{}); err == nil {
		t.Fatal("expected whitespace-only userID NOT to match a different peer pubkey")
	}
}
