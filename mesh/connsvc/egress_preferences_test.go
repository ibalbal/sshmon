package connsvc

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"sync"
	"testing"
	"time"

	"sshmon/mesh/conn"
	"sshmon/mesh/conn/bypass"
	"sshmon/mesh/connsvc/openssh"
	"sshmon/mesh/proto"
	"sshmon/mesh/sshcore"
)

func TestPreferencesLegacyMigrationAndFutureSchemaFailClosed(t *testing.T) {
	t.Run("legacy_unversioned_file_migrates_global_bypass_to_false_preserving_per_host", func(t *testing.T) {
		dir := t.TempDir()
		path := filepath.Join(dir, preferencesFile)
		legacy := []byte(`{"bypassTUN":true,"perHost":{"srv-keep-on":"on","srv-keep-off":"off"}}`)
		if err := os.WriteFile(path, legacy, 0o600); err != nil {
			t.Fatal(err)
		}

		s := newHTTPContractService(t, Hooks{StateDir: dir, Caps: conn.PlatformCaps{BypassTUN: true}})
		prefs := s.Preferences()
		if prefs.BypassTUN || prefs.MeshBypassTUN || prefs.StrictEgress || prefs.AllowPublicDNSFallback {
			t.Fatalf("legacy unversioned file did not migrate global flags to false: %+v", prefs)
		}
		if prefs.PerHost["srv-keep-on"] != proto.BypassOn || prefs.PerHost["srv-keep-off"] != proto.BypassOff {
			t.Fatalf("legacy migration lost per-host overrides: %+v", prefs.PerHost)
		}
		// Check migrated on-disk file carries schemaVersion=2.
		var disk map[string]json.RawMessage
		if exists, err := readPreferenceJSON(path, &disk); err != nil || !exists || string(disk["schemaVersion"]) != "2" || string(disk["bypassTUN"]) != "false" {
			t.Fatalf("migrated disk file = %s (%v)", disk, err)
		}

		// Explicit user opt-in under schema v2 must persist across restart.
		put := requestHTTP(t, s, http.MethodPut, "preferences", []byte(`{
			"bypassTUN": true,
			"perHost": {"srv-keep-on": "on"},
			"meshBypassTUN": true,
			"strictEgress": true,
			"allowPublicDNSFallback": true
		}`))
		if put.Code != http.StatusOK {
			t.Fatalf("PUT opt-in preferences: %d %s", put.Code, put.Body)
		}
		s.Close()

		reloaded, err := New(Hooks{StateDir: dir, Caps: conn.PlatformCaps{BypassTUN: true}})
		if err != nil {
			t.Fatal(err)
		}
		defer reloaded.Close()
		got := reloaded.Preferences()
		if !got.BypassTUN || !got.MeshBypassTUN || !got.StrictEgress || !got.AllowPublicDNSFallback || got.PerHost["srv-keep-on"] != proto.BypassOn {
			t.Fatalf("explicit schema v2 opt-in not preserved after restart: %+v", got)
		}
	})

	t.Run("legacy_migration_write_failure_fails_closed_and_retries_next_load", func(t *testing.T) {
		dir := t.TempDir()
		path := filepath.Join(dir, preferencesFile)
		legacy := []byte(`{"bypassTUN":true,"perHost":{"srv-a":"on"}}`)
		if err := os.WriteFile(path, legacy, 0o600); err != nil {
			t.Fatal(err)
		}
		// Make directory read-only so atomic temp-file creation fails during migration.
		if err := os.Chmod(dir, 0o500); err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { _ = os.Chmod(dir, 0o700) })

		s, err := New(Hooks{StateDir: dir, Caps: conn.PlatformCaps{BypassTUN: true}})
		if err != nil {
			t.Fatal(err)
		}
		got := s.Preferences()
		s.Close()
		if got.BypassTUN || got.MeshBypassTUN || got.StrictEgress || got.AllowPublicDNSFallback || got.PerHost["srv-a"] != proto.BypassOn {
			t.Fatalf("write-failed migration = %+v, want BypassTUN=false and srv-a=on", got)
		}
		afterFail, err := os.ReadFile(path)
		if err != nil || !bytes.Equal(afterFail, legacy) {
			t.Fatalf("original legacy file must remain intact on write failure: %s (%v)", afterFail, err)
		}

		// Restore directory writability and verify retry persists schemaVersion=2.
		if err := os.Chmod(dir, 0o700); err != nil {
			t.Fatal(err)
		}
		s2, err := New(Hooks{StateDir: dir, Caps: conn.PlatformCaps{BypassTUN: true}})
		if err != nil {
			t.Fatal(err)
		}
		defer s2.Close()
		var disk map[string]json.RawMessage
		if exists, err := readPreferenceJSON(path, &disk); err != nil || !exists || string(disk["schemaVersion"]) != "2" {
			t.Fatalf("retried migration did not persist schemaVersion=2: %s (%v)", disk, err)
		}
	})

	t.Run("future_schema_with_unknown_perhost_value_fails_closed_rejects_put_and_preserves_bytes", func(t *testing.T) {
		dir := t.TempDir()
		path := filepath.Join(dir, preferencesFile)
		// Includes an unknown future perHost enum value AND extra future top-level key.
		future := []byte(`{"schemaVersion":99,"bypassTUN":true,"perHost":{"srv-a":"strict_future_v99"},"futureField":"keep","meshBypassTUN":true,"strictEgress":true,"allowPublicDNSFallback":true}`)
		if err := os.WriteFile(path, future, 0o600); err != nil {
			t.Fatal(err)
		}

		s := newHTTPContractService(t, Hooks{StateDir: dir, Caps: conn.PlatformCaps{BypassTUN: true}})
		got := s.Preferences()
		if got.BypassTUN || got.MeshBypassTUN || got.StrictEgress || got.AllowPublicDNSFallback || len(got.PerHost) != 0 {
			t.Fatalf("future schema must fail closed in memory, got %+v", got)
		}

		// Ordinary PUT must be rejected with HTTP 403 policyDenied and MUST NOT overwrite disk bytes.
		put := requestHTTP(t, s, http.MethodPut, "preferences", []byte(`{"bypassTUN":false,"perHost":{}}`))
		if put.Code != http.StatusForbidden {
			t.Fatalf("PUT on future schema = %d %s, want 403 Forbidden", put.Code, put.Body)
		}
		apiErr := decodeHTTPContract[conn.APIError](t, put.Body.Bytes())
		if apiErr.Code != conn.ErrCodePolicyDenied {
			t.Fatalf("PUT on future schema code = %q, want policyDenied", apiErr.Code)
		}
		s.Close()

		// Exact bytes on disk must remain untouched across startup, rejected PUT, and restart.
		raw, err := os.ReadFile(path)
		if err != nil || !bytes.Equal(raw, future) {
			t.Fatalf("future schema file was modified on disk: %s (%v)", raw, err)
		}
		s2, err := New(Hooks{StateDir: dir, Caps: conn.PlatformCaps{BypassTUN: true}})
		if err != nil {
			t.Fatalf("future schema restart failed: %v", err)
		}
		defer s2.Close()
		rawAfterRestart, err := os.ReadFile(path)
		if err != nil || !bytes.Equal(rawAfterRestart, future) {
			t.Fatalf("future schema file changed on restart: %s (%v)", rawAfterRestart, err)
		}
	})

	t.Run("legacy_put_omitting_new_fields_preserves_stored_values_and_explicit_false_clears", func(t *testing.T) {
		dir := t.TempDir()
		s := newHTTPContractService(t, Hooks{StateDir: dir, Caps: conn.PlatformCaps{BypassTUN: true}})

		// Opt in to all HARD-P0-5 flags.
		put1 := requestHTTP(t, s, http.MethodPut, "preferences", []byte(`{
			"bypassTUN": true,
			"perHost": {"srv-a": "on"},
			"meshBypassTUN": true,
			"strictEgress": true,
			"allowPublicDNSFallback": true
		}`))
		if put1.Code != http.StatusOK {
			t.Fatalf("PUT opt-in: %d %s", put1.Code, put1.Body)
		}

		// Legacy client sends only bypassTUN + perHost (omitting the 3 new fields).
		putLegacy := requestHTTP(t, s, http.MethodPut, "preferences", []byte(`{
			"bypassTUN": false,
			"perHost": {"srv-a": "off"}
		}`))
		if putLegacy.Code != http.StatusOK {
			t.Fatalf("legacy PUT: %d %s", putLegacy.Code, putLegacy.Body)
		}
		afterLegacy := s.Preferences()
		if afterLegacy.BypassTUN || afterLegacy.PerHost["srv-a"] != proto.BypassOff {
			t.Fatalf("legacy PUT did not apply bypassTUN/perHost: %+v", afterLegacy)
		}
		if !afterLegacy.MeshBypassTUN || !afterLegacy.StrictEgress || !afterLegacy.AllowPublicDNSFallback {
			t.Fatalf("legacy PUT clobbered omitted new fields: %+v", afterLegacy)
		}

		// Explicit false values MUST clear the stored flags.
		putClear := requestHTTP(t, s, http.MethodPut, "preferences", []byte(`{
			"bypassTUN": false,
			"perHost": {},
			"meshBypassTUN": false,
			"strictEgress": false,
			"allowPublicDNSFallback": false
		}`))
		if putClear.Code != http.StatusOK {
			t.Fatalf("explicit clear PUT: %d %s", putClear.Code, putClear.Body)
		}
		afterClear := s.Preferences()
		if afterClear.MeshBypassTUN || afterClear.StrictEgress || afterClear.AllowPublicDNSFallback {
			t.Fatalf("explicit false did not clear stored flags: %+v", afterClear)
		}
	})
}

func TestServicePoolPolicyTransitionsAllowActiveCoexistenceAndBlockStaleFirstAuth(t *testing.T) {
	mock := startHTTPContractSSHServer(t, "", "")
	var dialMu sync.Mutex
	var dialedOpts []bypass.DialOptions
	s := newHTTPContractService(t, Hooks{
		Caps: conn.PlatformCaps{OpenSSH: true, BypassTUN: true},
		DialTCP: func(ctx context.Context, network, addr string, opts bypass.DialOptions) (net.Conn, bypass.Bound, error) {
			dialMu.Lock()
			dialedOpts = append(dialedOpts, opts)
			dialMu.Unlock()
			return mock.dial(ctx, network, addr, opts)
		},
	})
	targetA := httpGolden[conn.RetireRequest](t, "servers.retire.request").ConnectionTarget
	targetA.ServerID = "host-a"
	targetA.BypassOverride = proto.BypassInherit
	targetB := targetA
	targetB.ServerID = "host-b"
	targetB.Host = "192.0.2.55"
	if err := s.trust.Accept(targetA.Host, targetA.Port, mock.key, true); err != nil {
		t.Fatal(err)
	}
	if err := s.trust.Accept(targetB.Host, targetB.Port, mock.key, true); err != nil {
		t.Fatal(err)
	}

	// Start with BypassTUN=true (bestEffort for host-a), host-b explicitly off (directOS).
	if res := requestHTTP(t, s, http.MethodPut, "preferences", []byte(`{
		"bypassTUN": true,
		"perHost": {"host-b": "off"},
		"strictEgress": false,
		"allowPublicDNSFallback": false
	}`)); res.Code != http.StatusOK {
		t.Fatalf("initial PUT: %d %s", res.Code, res.Body)
	}

	beginReal := func(target conn.ConnectionTarget) (*sshBusiness, conn.RoutePlan) {
		t.Helper()
		plan, err := s.planner.Plan(t.Context(), target)
		if err != nil {
			t.Fatalf("Plan(%s): %v", target.ServerID, err)
		}
		req := httptest.NewRequest(http.MethodPost, "/v1/conn/ticket", nil)
		req.Header.Set("AirTTY-Instance", "primary")
		b, err := s.beginSSH(req, plan, "req-"+target.ServerID, "")
		if err != nil {
			t.Fatalf("beginSSH(%s): %v", target.ServerID, err)
		}
		t.Cleanup(b.Close)
		return b, plan
	}

	// 1. Open active session on host-a (bestEffort) and host-b (directOS, unaffected).
	bizA1, _ := beginReal(targetA)
	pcA1, err := s.dialBusiness(t.Context(), bizA1, "")
	if err != nil {
		t.Fatalf("dialBusiness host-a bestEffort: %v", err)
	}
	defer pcA1.Release()

	bizB1, _ := beginReal(targetB)
	pcB1, err := s.dialBusiness(t.Context(), bizB1, "")
	if err != nil {
		t.Fatalf("dialBusiness host-b directOS: %v", err)
	}
	// Release host-b so it stays idle in the pool; toggling StrictEgress must NOT disturb host-b!
	pcB1.Release()

	// Also obtain a pre-switch unauthenticated owner on host-a (pending first-auth).
	bizPending, _ := beginReal(targetA)

	// Open an active OpenSSH external scope under bestEffort on host-a.
	extA1Ctx, extA1Gen, err := bizA1.owner.ExternalScope()
	if err != nil {
		t.Fatalf("ExternalScope bestEffort: %v", err)
	}

	dialMu.Lock()
	dialsBeforeSwitch := len(dialedOpts)
	dialMu.Unlock()
	if dialsBeforeSwitch != 2 {
		t.Fatalf("expected 2 initial dials (host-a + host-b), got %d", dialsBeforeSwitch)
	}

	// 2. Switch StrictEgress: false -> true while pcA1 is still active!
	if res := requestHTTP(t, s, http.MethodPut, "preferences", []byte(`{
		"bypassTUN": true,
		"perHost": {"host-b": "off"},
		"strictEgress": true,
		"allowPublicDNSFallback": false
	}`)); res.Code != http.StatusOK {
		t.Fatalf("strict PUT: %d %s", res.Code, res.Body)
	}

	// Active host-a bestEffort session & OpenSSH external scope MUST stay alive undisturbed!
	if !pcA1.IsAlive() || extA1Ctx.Err() != nil {
		t.Fatal("policy switch killed active bestEffort SSH session or OpenSSH scope")
	}

	// Pre-switch unauthenticated owner MUST NOT borrow pcA1 or dial under stale bestEffort!
	if _, err := s.dialBusiness(t.Context(), bizPending, ""); err == nil {
		t.Fatal("pre-switch unauthenticated owner unexpectedly succeeded after policy switch")
	} else if apiErr := conn.ToAPIError(err, ""); apiErr.Code != conn.ErrCodePolicyDenied {
		t.Fatalf("pre-switch unauthenticated owner err = %+v, want policyDenied", apiErr)
	}

	// 3. New host-a session under StrictEgress MUST succeed immediately with a distinct ConnKey,
	//    fresh strict DialTCP (zero borrowing of pcA1), and distinct OpenSSH ExternalScope generation!
	bizA2, _ := beginReal(targetA)
	if bizA2.owner.Key() == bizA1.owner.Key() {
		t.Fatal("bestEffort and strict sessions collided on identical ConnKey")
	}
	_, extA2Gen, err := bizA2.owner.ExternalScope()
	if err != nil || extA2Gen == extA1Gen {
		t.Fatalf("strict OpenSSH ExternalScope gen=%d (old=%d) err=%v", extA2Gen, extA1Gen, err)
	}
	pcA2, err := s.dialBusiness(t.Context(), bizA2, "")
	if err != nil {
		t.Fatalf("new strict session blocked while active bestEffort session alive: %v", err)
	}
	defer pcA2.Release()

	dialMu.Lock()
	afterStrictDials := append([]bypass.DialOptions(nil), dialedOpts...)
	dialMu.Unlock()
	if len(afterStrictDials) != 3 || afterStrictDials[2].Decision.Mode != bypass.EgressBypassStrict {
		t.Fatalf("expected 3rd dial to be fresh EgressBypassStrict, got %+v", afterStrictDials)
	}

	// 4. Unaffected host-b (PerHost["host-b"]=off -> DirectOS) MUST reuse its existing idle transport!
	bizB2, _ := beginReal(targetB)
	pcB2, err := s.dialBusiness(t.Context(), bizB2, "")
	if err != nil {
		t.Fatalf("unaffected host-b dial failed: %v", err)
	}
	defer pcB2.Release()
	dialMu.Lock()
	dialsAfterHostB := len(dialedOpts)
	dialMu.Unlock()
	if dialsAfterHostB != 3 {
		t.Fatalf("unaffected host-b was needlessly retired/redialed: dials=%d want 3", dialsAfterHostB)
	}

	// 5. Switching strict -> bestEffort while pcA1 is still active MUST also succeed without ErrScopeInvalidated!
	if res := requestHTTP(t, s, http.MethodPut, "preferences", []byte(`{
		"bypassTUN": true,
		"perHost": {"host-b": "off"},
		"strictEgress": false,
		"allowPublicDNSFallback": false
	}`)); res.Code != http.StatusOK {
		t.Fatalf("revert PUT: %d %s", res.Code, res.Body)
	}
	bizA3, _ := beginReal(targetA)
	pcA3, err := s.dialBusiness(t.Context(), bizA3, "")
	if err != nil {
		t.Fatalf("revert to bestEffort while original session active failed: %v", err)
	}
	pcA3.Release()
	if bizA3.req.EgressMode != bypass.EgressBypassBestEffort {
		t.Fatalf("reverted request EgressMode = %q, want bypassBestEffort", bizA3.req.EgressMode)
	}
	// Suppress unused import check on sshcore (used for type verification).
	var _ *sshcore.BusinessOwner = bizA3.owner
}

type stubOpenSSHEgressResolver struct {
	execPath string
}

func (r stubOpenSSHEgressResolver) Executable() string { return r.execPath }

func (r stubOpenSSHEgressResolver) Resolve(_ context.Context, host, _ string) (conn.SSHConfigResult, error) {
	if host == "strict-openssh-alias" {
		return conn.SSHConfigResult{GSSAPIAuthentication: true}, nil
	}
	return conn.SSHConfigResult{}, nil
}

func TestServiceRecoverOpenSSHDialOneShotBypassOffAndToggleBack(t *testing.T) {
	mock := startHTTPContractSSHServer(t, "", "")
	// Short temp root so OpenSSH MasterManager ControlPath stays well below macOS sun_path limit.
	dir, err := os.MkdirTemp("/tmp", "airtty-r4-ossh-")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.RemoveAll(dir) })
	stubBin := filepath.Join(dir, "stub-ssh")
	if err := os.WriteFile(stubBin, []byte("#!/bin/sh\nexit 1\n"), 0o700); err != nil {
		t.Fatal(err)
	}

	var dialMu sync.Mutex
	var dialed []bypass.DialOptions
	var dialedConns []net.Conn
	s := newHTTPContractService(t, Hooks{
		StateDir:      dir,
		Executable:    stubBin,
		ControlSocket: filepath.Join(dir, "control.sock"),
		SSHConfig:     stubOpenSSHEgressResolver{execPath: stubBin},
		Caps:          conn.PlatformCaps{OpenSSH: true, BypassTUN: true},
		DialTCP: func(ctx context.Context, network, addr string, opts bypass.DialOptions) (net.Conn, bypass.Bound, error) {
			dialMu.Lock()
			dialed = append(dialed, opts)
			dialMu.Unlock()
			c, bound, derr := mock.dial(ctx, network, addr, opts)
			if derr == nil && c != nil {
				dialMu.Lock()
				dialedConns = append(dialedConns, c)
				dialMu.Unlock()
			}
			return c, bound, derr
		},
	})
	if s.masters == nil {
		t.Fatalf("expected real openshh.MasterManager initialized on Service, masterErr=%v", s.masterErr)
	}

	baseTarget := httpGolden[conn.RetireRequest](t, "servers.retire.request").ConnectionTarget
	baseTarget.ServerID = "srv-recover"
	baseTarget.BypassOverride = proto.BypassInherit
	if err := s.trust.Accept(baseTarget.Host, baseTarget.Port, mock.key, true); err != nil {
		t.Fatal(err)
	}

	beginReal := func(target conn.ConnectionTarget) (*sshBusiness, conn.RoutePlan) {
		t.Helper()
		plan, err := s.planner.Plan(t.Context(), target)
		if err != nil {
			t.Fatalf("Plan(%s): %v", target.ServerID, err)
		}
		req := httptest.NewRequest(http.MethodPost, "/v1/conn/ticket", nil)
		req.Header.Set("AirTTY-Instance", "primary")
		b, err := s.beginSSH(req, plan, "req-"+target.ServerID, "")
		if err != nil {
			t.Fatalf("beginSSH(%s): %v", target.ServerID, err)
		}
		t.Cleanup(b.Close)
		return b, plan
	}

	// 1. P1 #1: ConnKey includes BypassOverride so Inherit and Off on the SAME server NEVER share
	//    a scope epoch or overwrite each other's BypassOverride! Publishing an Inherit RetireRecord
	//    does NOT retire the active Inherit scope on srv-recover.
	sameOffTarget := baseTarget
	sameOffTarget.BypassOverride = proto.BypassOff
	bizSameInherit, planSameInherit := beginReal(baseTarget)
	bizSameOff, _ := beginReal(sameOffTarget)
	if bizSameInherit.owner.Key() == bizSameOff.owner.Key() {
		t.Fatal("Inherit and BypassOff collided on identical ConnKey")
	}
	pcSameOff, err := s.dialBusiness(t.Context(), bizSameOff, "")
	if err != nil {
		t.Fatalf("same-server BypassOff dial: %v", err)
	}
	pcSameOff.Release()
	bizSameOff.Close()
	pcRec, err := s.dialBusiness(t.Context(), bizSameInherit, "")
	if err != nil {
		t.Fatalf("initial DirectOS dial on srv-recover: %v", err)
	}
	dialMu.Lock()
	recConn := dialedConns[len(dialedConns)-1]
	dialMu.Unlock()
	if !pcRec.IsAlive() {
		t.Fatal("expected initial DirectOS SSH transport to be alive before severing")
	}

	// Publish RetireRecord for Inherit on srv-recover while both Inherit & Off existed:
	// Inherit scope MUST remain valid (not retired by BypassOff overwriting shared epoch!).
	account, _, err := s.requestAccount()
	if err != nil {
		t.Fatal(err)
	}
	inheritReq := conn.BuildConnectionRequest(planSameInherit, planSameInherit.Candidates[0])
	idCtx := s.identityContext(account, baseTarget)
	idCtx.EffectiveEngine = string(planSameInherit.Candidates[0].Engine)
	idCtx.ReuseDomain = "app"
	if err := s.pool.RetireRecord(inheritReq, idCtx, 5); err != nil {
		t.Fatalf("RetireRecord(inherit): %v", err)
	}
	bizInheritAfterRetire, _ := beginReal(baseTarget)
	pcInheritReuse, err := s.dialBusiness(t.Context(), bizInheritAfterRetire, "")
	if err != nil {
		t.Fatalf("new Inherit session blocked after BypassOff coexisted + RetireRecord(inherit): %v", err)
	}
	pcInheritReuse.Release()

	// Dedicated one-shot BypassOff server: idle transport MUST stay untouched when global BypassTUN flips!
	oneShotOffTarget := baseTarget
	oneShotOffTarget.ServerID = "srv-oneshot-off"
	oneShotOffTarget.BypassOverride = proto.BypassOff
	bizOff1, _ := beginReal(oneShotOffTarget)
	pcOff1, err := s.dialBusiness(t.Context(), bizOff1, "")
	if err != nil {
		t.Fatalf("one-shot BypassOff initial dial: %v", err)
	}
	pcOff1.Release()

	// 2. Actively sever the underlying TCP connection of pcRec, flip DirectOS -> Strict, and
	//    verify real Recover refuses to redial under the superseded DirectOS policy (0 dials)!
	if err := recConn.Close(); err != nil {
		t.Fatalf("close underlying TCP conn: %v", err)
	}
	deadline := time.Now().Add(2 * time.Second)
	for pcRec.IsAlive() && time.Now().Before(deadline) {
		time.Sleep(10 * time.Millisecond)
	}
	if pcRec.IsAlive() {
		t.Fatal("severed TCP connection did not transition pcRec to dead")
	}

	dialMu.Lock()
	dialsBefore := len(dialed)
	dialMu.Unlock()

	if res := requestHTTP(t, s, http.MethodPut, "preferences", []byte(`{
		"bypassTUN": true,
		"perHost": {},
		"strictEgress": true,
		"allowPublicDNSFallback": false
	}`)); res.Code != http.StatusOK {
		t.Fatalf("enable strict PUT: %d %s", res.Code, res.Body)
	}

	// One-shot BypassOff idle connection MUST still be reused after global BypassTUN flip (0 new dials)!
	bizOffReuse, _ := beginReal(oneShotOffTarget)
	pcOffReuse, err := s.dialBusiness(t.Context(), bizOffReuse, "")
	if err != nil {
		t.Fatalf("one-shot BypassOff reuse after global toggle: %v", err)
	}
	pcOffReuse.Release()
	dialMu.Lock()
	dialsAfterOff := len(dialed)
	dialMu.Unlock()
	if dialsAfterOff != dialsBefore {
		t.Fatalf("one-shot BypassOff idle transport was needlessly pruned: dials=%d want %d", dialsAfterOff, dialsBefore)
	}

	// Real disconnect Recover on severed pcRec MUST refuse to dial under superseded DirectOS policy!
	ptyHost := &sshCorePTY{service: s, business: bizSameInherit, plan: planSameInherit}
	recBiz := ptyHost.recoveryBusiness(&session{plan: planSameInherit, target: planSameInherit.Target})
	if _, err := s.dialBusiness(t.Context(), recBiz, ""); err == nil {
		t.Fatal("post-switch Recover unexpectedly dialed under superseded DirectOS policy")
	} else if apiErr := conn.ToAPIError(err, ""); apiErr.Code != conn.ErrCodeAuthRequired || apiErr.Reason != conn.AuthRequiredConfigChanged {
		t.Fatalf("post-switch Recover err = %+v, want authRequired/configChanged", apiErr)
	}
	dialMu.Lock()
	dialsAfterRecover := len(dialed)
	dialMu.Unlock()
	if dialsAfterRecover != dialsBefore {
		t.Fatalf("post-switch Recover made %d unexpected TCP dials under old policy", dialsAfterRecover-dialsBefore)
	}

	// 3. Real MasterManager + prepareScopedOpenSSH -> Strict -> DirectOS -> handleOpenSSHDial rejects
	//    drifted grant (0 dials, never attaching DirectOS to Strict master scope!) -> toggle-back
	//    DirectOS -> Strict yields fresh un-reused Strict master and dials EgressBypassStrict!
	osshTarget := baseTarget
	osshTarget.ServerID = "srv-openssh-master"
	osshTarget.SSHConfigAlias = "strict-openssh-alias"
	th, tp, ts := conn.TrustName(osshTarget)
	if err := s.trust.AcceptWithScope(th, tp, mock.key, false, ts); err != nil {
		t.Fatal(err)
	}
	bizStrict1, planStrict1 := beginReal(osshTarget)
	if len(planStrict1.Candidates) == 0 || planStrict1.Candidates[0].Engine != proto.EngineOpenSSH {
		t.Fatalf("expected OpenSSH plan for strict-openssh-alias, got %+v", planStrict1.Candidates)
	}
	sess1 := &session{id: "sess-ossh-strict-1", ctx: t.Context(), kind: conn.StreamKindExec, target: osshTarget, plan: planStrict1, business: bizStrict1}
	s.mu.Lock()
	s.sessions[sess1.id] = sess1
	s.mu.Unlock()
	t.Cleanup(func() {
		s.mu.Lock()
		delete(s.sessions, sess1.id)
		s.mu.Unlock()
	})

	inv1, grant1, err := s.prepareScopedOpenSSH(t.Context(), sess1, bizStrict1, "", openssh.Script, "")
	if err != nil {
		t.Fatalf("prepareScopedOpenSSH(strict): %v", err)
	}
	token1 := inv1.Env["AIRTTY_HELPER_TOKEN"]
	if token1 == "" || inv1.Master == nil || inv1.Reused {
		t.Fatalf("expected fresh real OpenSSH master & helper token, got reused=%t master=%p tokenLen=%d", inv1.Reused, inv1.Master, len(token1))
	}

	// Flip Strict -> DirectOS BEFORE helper dials!
	if res := requestHTTP(t, s, http.MethodPut, "preferences", []byte(`{
		"bypassTUN": false,
		"perHost": {},
		"strictEgress": false,
		"allowPublicDNSFallback": false
	}`)); res.Code != http.StatusOK {
		t.Fatalf("switch to DirectOS PUT: %d %s", res.Code, res.Body)
	}

	// Drifted grant MUST be rejected fail-closed by handleOpenSSHDial (0 dials, NEVER attaching DirectOS to Strict master!).
	driftedReq := httptest.NewRequest(http.MethodGet, openssh.InternalDialPath, nil)
	driftedReq.Header.Set(openssh.HelperTokenHeader, token1)
	driftedReq.Header.Set("Connection", "Upgrade")
	driftedReq.Header.Set("Upgrade", "sshmon-bridge")
	driftedRec := httptest.NewRecorder()
	s.Handler().ServeHTTP(driftedRec, driftedReq)
	var driftedErr conn.APIError
	if err := json.Unmarshal(driftedRec.Body.Bytes(), &driftedErr); err != nil || driftedErr.Code != conn.ErrCodePolicyDenied {
		t.Fatalf("drifted handleOpenSSHDial resp = %d %s (decoded=%+v), want policyDenied", driftedRec.Code, driftedRec.Body.String(), driftedErr)
	}
	if grant1.master.Authenticated() {
		t.Fatal("drifted DirectOS dial polluted Strict MasterManager scope")
	}
	dialMu.Lock()
	dialsAfterDrifted := len(dialed)
	dialMu.Unlock()
	if dialsAfterDrifted != dialsBefore {
		t.Fatalf("drifted Strict->DirectOS OpenSSH grant made %d unexpected TCP dials, want 0", dialsAfterDrifted-dialsBefore)
	}
	inv1.Cleanup()

	// Pre-switch unauthenticated OpenSSH business obtained under DirectOS, then flipped back to Strict:
	// prepareScopedOpenSSH MUST reject it BEFORE touching MasterManager!
	bizDirectStale, planDirectStale := beginReal(osshTarget)
	if res := requestHTTP(t, s, http.MethodPut, "preferences", []byte(`{
		"bypassTUN": true,
		"perHost": {},
		"strictEgress": true,
		"allowPublicDNSFallback": false
	}`)); res.Code != http.StatusOK {
		t.Fatalf("toggle-back Strict PUT: %d %s", res.Code, res.Body)
	}
	if _, _, err := s.prepareScopedOpenSSH(t.Context(), &session{plan: planDirectStale, target: planDirectStale.Target}, bizDirectStale, "", openssh.Script, ""); !errors.Is(err, sshcore.ErrScopeInvalidated) && conn.ToAPIError(err, "").Code != conn.ErrCodePolicyDenied {
		t.Fatalf("stale DirectOS prepareScopedOpenSSH after toggle-back Strict err = %v, want ErrScopeInvalidated/policyDenied", err)
	}

	// New Strict OpenSSH session after DirectOS -> Strict toggle-back gets a fresh master (Reused=false,
	// zero DirectOS reuse!) and handleOpenSSHDial dials with EgressBypassStrict!
	bizStrict2, planStrict2 := beginReal(osshTarget)
	sess2 := &session{id: "sess-ossh-strict-2", ctx: t.Context(), kind: conn.StreamKindExec, target: osshTarget, plan: planStrict2, business: bizStrict2}
	s.mu.Lock()
	s.sessions[sess2.id] = sess2
	s.mu.Unlock()
	t.Cleanup(func() {
		s.mu.Lock()
		delete(s.sessions, sess2.id)
		s.mu.Unlock()
	})
	inv2, _, err := s.prepareScopedOpenSSH(t.Context(), sess2, bizStrict2, "", openssh.Script, "")
	if err != nil {
		t.Fatalf("prepareScopedOpenSSH(strict toggle-back): %v", err)
	}
	defer inv2.Cleanup()
	if inv2.Reused {
		t.Fatal("toggle-back Strict OpenSSH session unexpectedly reused a stale master")
	}
	validReq := httptest.NewRequest(http.MethodGet, openssh.InternalDialPath, nil)
	validReq.Header.Set(openssh.HelperTokenHeader, inv2.Env["AIRTTY_HELPER_TOKEN"])
	validReq.Header.Set("Connection", "Upgrade")
	validReq.Header.Set("Upgrade", "sshmon-bridge")
	validRec := httptest.NewRecorder()
	s.Handler().ServeHTTP(validRec, validReq)
	dialMu.Lock()
	dialsAfterValid := len(dialed)
	var lastDial bypass.DialOptions
	if dialsAfterValid > 0 {
		lastDial = dialed[dialsAfterValid-1]
	}
	dialMu.Unlock()
	if dialsAfterValid != dialsBefore+1 || lastDial.Decision.Mode != bypass.EgressBypassStrict {
		t.Fatalf("valid Strict handleOpenSSHDial = (dials=%d want %d, mode=%q want bypassStrict)",
			dialsAfterValid, dialsBefore+1, lastDial.Decision.Mode)
	}

	// ProxyCommand under Strict is rejected with ErrRouteUnavailable by validateOpenSSHGrantEgress.
	proxyPlan := planStrict2
	proxyPlan.Target.DialCommand = "echo should-not-run"
	if err := s.validateOpenSSHGrantEgress(proxyPlan); !errors.Is(err, conn.ErrRouteUnavailable) {
		t.Fatalf("validateOpenSSHGrantEgress strict ProxyCommand err = %v, want ErrRouteUnavailable", err)
	}

	// 4. RetireRecord during policy B (strict) followed by toggle-back B -> A (DirectOS) while
	//    original active DirectOS owner still exists MUST NOT block new DirectOS sessions!
	strictPlan, err := s.planner.Plan(t.Context(), baseTarget)
	if err != nil {
		t.Fatalf("Plan(strict): %v", err)
	}
	strictReq := conn.BuildConnectionRequest(strictPlan, strictPlan.Candidates[0])
	if err := s.pool.RetireRecord(strictReq, idCtx, 10); err != nil {
		t.Fatalf("RetireRecord(strict): %v", err)
	}
	if res := requestHTTP(t, s, http.MethodPut, "preferences", []byte(`{
		"bypassTUN": false,
		"perHost": {},
		"strictEgress": false,
		"allowPublicDNSFallback": false
	}`)); res.Code != http.StatusOK {
		t.Fatalf("toggle-back DirectOS PUT: %d %s", res.Code, res.Body)
	}
	bizToggleBack, _ := beginReal(baseTarget)
	pcToggleBack, err := s.dialBusiness(t.Context(), bizToggleBack, "")
	if err != nil {
		t.Fatalf("toggle-back to DirectOS blocked after RetireRecord: %v", err)
	}
	pcToggleBack.Release()
	pcRec.Release()
}

func TestServiceEgressPolicyDecouplingAndStrictFailClosed(t *testing.T) {
	var seenOpts []bypass.DialOptions
	s := newHTTPContractService(t, Hooks{
		Caps: conn.PlatformCaps{BypassTUN: true},
		DialTCP: func(_ context.Context, _, _ string, opts bypass.DialOptions) (net.Conn, bypass.Bound, error) {
			seenOpts = append(seenOpts, opts)
			if opts.Decision.Mode == bypass.EgressBypassStrict {
				return nil, bypass.Bound{}, bypass.RouteUnavailable(opts.Purpose, "strict physical interface bind failed", nil)
			}
			return nil, bypass.Bound{}, errors.New("test stops before handshake")
		},
	})

	// Fresh desktop defaults: everything is DirectOS and public DNS/STUN are off.
	policy := s.EgressPolicy()
	if dec := policy.ResolveDialPolicy(bypass.EgressDirectSSH, "srv-1"); dec.Mode != bypass.EgressDirectOS || dec.AllowPublicDNSFallback || dec.AllowPublicSTUN || !dec.AllowCoordinatorSTUN {
		t.Fatalf("fresh directSSH policy = %+v", dec)
	}
	for _, p := range []bypass.EgressPurpose{bypass.EgressMeshPeer, bypass.EgressCoordination, bypass.EgressRelayUDP, bypass.EgressRelayWSS, bypass.EgressSTUN, bypass.EgressDNS} {
		if dec := policy.ResolveDialPolicy(p, ""); dec.Mode != bypass.EgressDirectOS || dec.AllowPublicDNSFallback || dec.AllowPublicSTUN {
			t.Fatalf("fresh %s policy = %+v", p, dec)
		}
	}

	// Enable single-host SSH bypass + StrictEgress ONLY (MeshBypassTUN stays false).
	res := requestHTTP(t, s, http.MethodPut, "preferences", []byte(`{
		"bypassTUN": false,
		"perHost": {"airtty-example": "on"},
		"meshBypassTUN": false,
		"strictEgress": true,
		"allowPublicDNSFallback": false
	}`))
	if res.Code != http.StatusOK {
		t.Fatalf("PUT preferences: %d %s", res.Code, res.Body)
	}

	// Verify DirectSSH host gets strict bypass while all Mesh purposes stay DirectOS!
	if dec := policy.ResolveDialPolicy(bypass.EgressDirectSSH, "airtty-example"); dec.Mode != bypass.EgressBypassStrict {
		t.Fatalf("single-host directSSH policy = %+v, want bypassStrict", dec)
	}
	if dec := policy.ResolveDialPolicy(bypass.EgressDirectSSH, "other-host"); dec.Mode != bypass.EgressDirectOS {
		t.Fatalf("other-host directSSH policy = %+v, want directOS", dec)
	}
	for _, p := range []bypass.EgressPurpose{bypass.EgressMeshPeer, bypass.EgressCoordination, bypass.EgressRelayUDP, bypass.EgressRelayWSS, bypass.EgressSTUN, bypass.EgressDNS} {
		if dec := policy.ResolveDialPolicy(p, ""); dec.Mode != bypass.EgressDirectOS {
			t.Fatalf("single-host SSH bypass leaked into %s: %+v", p, dec)
		}
	}

	// Run /v1/conn/test against airtty-example -> must pass EgressBypassStrict into DialTCP and fail closed with routeUnavailable!
	probe := httpGolden[conn.TestRequest](t, "test.request")
	probe.Target.BypassOverride = proto.BypassInherit
	testRes := requestHTTP(t, s, http.MethodPost, "test", marshalHTTPFixture(t, probe))
	if testRes.Code != http.StatusOK {
		t.Fatalf("POST test: %d %s", testRes.Code, testRes.Body)
	}
	if len(seenOpts) != 1 || seenOpts[0].Decision.Mode != bypass.EgressBypassStrict || seenOpts[0].Decision.AllowPublicDNSFallback || seenOpts[0].Purpose != bypass.EgressDirectSSH {
		t.Fatalf("unexpected DialTCP opts: %+v", seenOpts)
	}
	report := decodeHTTPContract[conn.TestResponse](t, testRes.Body.Bytes())
	if report.OK || report.Error == "" {
		t.Fatalf("expected strict bypass failure in probe report, got %+v", report)
	}
}
