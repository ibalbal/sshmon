package server

import (
	"crypto/ed25519"
	"crypto/rand"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"math"
	"net/http"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"sshmon/mesh/proto"
)

func installTestTeamLicense(t *testing.T, srv *Server, maxNodes int) {
	t.Helper()
	pub, priv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatalf("generate test license key: %v", err)
	}
	now := time.Now().UTC()
	tok, err := SignLicense(LicensePayload{
		LicenseID:     "test-team-license",
		Tier:          LicenseTierTeam,
		Subject:       "test-suite@example.com",
		MaxNodes:      maxNodes,
		IssuedAtUnix:  now.Add(-time.Hour).Unix(),
		ExpiresAtUnix: now.Add(24 * time.Hour).Unix(),
	}, priv)
	if err != nil {
		t.Fatalf("sign test team license: %v", err)
	}
	srv.LicenseVerifier().SetLicense(tok, pub)
}

func TestLicenseVerifierDefaultsToFreePersonalFiveNodes(t *testing.T) {
	v := NewLicenseVerifier("", "")
	st := v.Status()
	if st.Configured || !st.Valid {
		t.Fatalf("expected unconfigured valid default status, got %+v", st)
	}
	if st.State != LicenseStateFreeDefault || st.Tier != LicenseTierFreePersonal {
		t.Fatalf("expected free_default/free_personal, got %+v", st)
	}
	if st.EffectiveMaxNodes != DefaultFreePersonalMaxNodes || st.LicensedMaxNodes != 5 {
		t.Fatalf("expected MaxNodes=5, got %+v", st)
	}
	if err := v.CheckLicenseNodeQuota(4); err != nil {
		t.Fatalf("expected 4 active nodes allowed under free tier, got %v", err)
	}
	if err := v.CheckLicenseNodeQuota(5); !errors.Is(err, ErrLicenseNodeQuotaExceeded) {
		t.Fatalf("expected ErrLicenseNodeQuotaExceeded at 5 active nodes, got %v", err)
	}
}

func TestLicenseVerifierEd25519SignVerifyAndTamperRejection(t *testing.T) {
	pub, priv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	otherPub, _, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}

	now := time.Date(2026, 12, 7, 12, 0, 0, 0, time.UTC)
	teamPayload := LicensePayload{
		LicenseID:     "lic-team-001",
		Tier:          LicenseTierTeam,
		Subject:       "acme-eng@example.com",
		MaxNodes:      25,
		IssuedAtUnix:  now.Add(-24 * time.Hour).Unix(),
		ExpiresAtUnix: now.Add(30 * 24 * time.Hour).Unix(),
		Features:      []string{"apns_approvals", "mysql_ha", "audit_log"},
	}
	token, err := SignLicense(teamPayload, priv)
	if err != nil {
		t.Fatalf("SignLicense failed: %v", err)
	}

	decoded, err := VerifyLicense(token, pub)
	if err != nil {
		t.Fatalf("VerifyLicense failed: %v", err)
	}
	if decoded.LicenseID != teamPayload.LicenseID || decoded.Tier != LicenseTierTeam || decoded.MaxNodes != 25 {
		t.Fatalf("unexpected decoded payload: %+v", decoded)
	}

	st := EvaluateLicenseStatus(token, pub, now)
	if !st.Configured || !st.Valid || st.State != LicenseStateActive || st.EffectiveMaxNodes != 25 || len(st.Features) != 3 {
		t.Fatalf("unexpected active team license status: %+v", st)
	}

	// Enterprise perpetual license (ExpiresAtUnix == 0).
	entToken, err := SignLicense(LicensePayload{
		LicenseID:     "lic-ent-001",
		Tier:          LicenseTierEnterprise,
		Subject:       "MegaCorp",
		MaxNodes:      500,
		IssuedAtUnix:  now.Unix(),
		ExpiresAtUnix: 0,
	}, priv)
	if err != nil {
		t.Fatal(err)
	}
	entSt := EvaluateLicenseStatus(entToken, pub, now.Add(10*365*24*time.Hour))
	if !entSt.Valid || entSt.State != LicenseStateActive || entSt.EffectiveMaxNodes != 500 {
		t.Fatalf("expected active perpetual enterprise license, got %+v", entSt)
	}

	// Tampered payload (raise MaxNodes 25 -> 999) rejected & fails closed to 5 nodes.
	parts := strings.Split(token, ".")
	tampered := teamPayload
	tampered.MaxNodes = 999
	tamperedRaw, _ := json.Marshal(tampered)
	tamperedTok := base64.RawURLEncoding.EncodeToString(tamperedRaw) + "." + parts[1]
	if _, err := VerifyLicense(tamperedTok, pub); err == nil {
		t.Fatal("expected VerifyLicense to reject tampered payload")
	}
	badSt := EvaluateLicenseStatus(tamperedTok, pub, now)
	if badSt.Valid || badSt.State != LicenseStateInvalid || badSt.EffectiveMaxNodes != DefaultFreePersonalMaxNodes {
		t.Fatalf("expected fail-closed invalid status (max 5), got %+v", badSt)
	}

	// Signature without domain prefix "airtty-license-v1:" MUST be rejected!
	rawJSON, _ := json.Marshal(teamPayload)
	undomainedSig := ed25519.Sign(priv, rawJSON)
	undomainedTok := base64.RawURLEncoding.EncodeToString(rawJSON) + "." + base64.RawURLEncoding.EncodeToString(undomainedSig)
	if _, err := VerifyLicense(undomainedTok, pub); err == nil {
		t.Fatal("expected VerifyLicense to reject signature lacking airtty-license-v1: domain prefix")
	}

	// Wrong public key or missing public key rejected.
	if _, err := VerifyLicense(token, otherPub); err == nil {
		t.Fatal("expected VerifyLicense to reject wrong Ed25519 public key")
	}
	if _, err := VerifyLicense(token, nil); err == nil {
		t.Fatal("expected VerifyLicense to reject nil public key")
	}
	if _, err := VerifyLicense("not-a-dotted-license", pub); err == nil {
		t.Fatal("expected VerifyLicense to reject malformed token")
	}

	// Invalid payload schema rejected by SignLicense.
	if _, err := SignLicense(LicensePayload{
		LicenseID:    "bad",
		Tier:         "pro_unknown",
		Subject:      "x",
		MaxNodes:     10,
		IssuedAtUnix: now.Unix(),
	}, priv); err == nil {
		t.Fatal("expected SignLicense to reject invalid tier")
	}
}

func TestLicenseVerifierExpiryGraceWindowAndPostGraceCap(t *testing.T) {
	pub, priv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}

	issued := time.Date(2026, 1, 1, 0, 0, 0, 0, time.UTC)
	expires := time.Date(2026, 12, 1, 0, 0, 0, 0, time.UTC)
	tok, err := SignLicense(LicensePayload{
		LicenseID:     "lic-grace-1",
		Tier:          LicenseTierTeam,
		Subject:       "team@example.com",
		MaxNodes:      25,
		IssuedAtUnix:  issued.Unix(),
		ExpiresAtUnix: expires.Unix(),
	}, priv)
	if err != nil {
		t.Fatal(err)
	}

	// 1 second before expiry -> active.
	stBefore := EvaluateLicenseStatus(tok, pub, expires.Add(-time.Second))
	if stBefore.State != LicenseStateActive || stBefore.GraceActive || stBefore.EffectiveMaxNodes != 25 {
		t.Fatalf("expected active before expiry, got %+v", stBefore)
	}

	// Exact expiry instant -> enters 14-day warning grace period with full MaxNodes preserved.
	stAt := EvaluateLicenseStatus(tok, pub, expires)
	if stAt.State != LicenseStateExpiredGrace || !stAt.GraceActive || stAt.GraceDaysRemaining != 14 || stAt.EffectiveMaxNodes != 25 || stAt.Warning == "" {
		t.Fatalf("expected 14-day grace at expiry, got %+v", stAt)
	}

	// Day 13.5 -> still in grace (1 day remaining).
	stLateGrace := EvaluateLicenseStatus(tok, pub, expires.Add(13*24*time.Hour+12*time.Hour))
	if stLateGrace.State != LicenseStateExpiredGrace || !stLateGrace.GraceActive || stLateGrace.GraceDaysRemaining != 1 || stLateGrace.EffectiveMaxNodes != 25 {
		t.Fatalf("expected grace active at day 13.5, got %+v", stLateGrace)
	}

	// Exactly 14 days past expiry -> capped at 5 for new node registrations.
	stCapped := EvaluateLicenseStatus(tok, pub, expires.Add(14*24*time.Hour))
	if stCapped.Valid || stCapped.State != LicenseStateExpiredCapped || stCapped.GraceActive || stCapped.EffectiveMaxNodes != DefaultFreePersonalMaxNodes {
		t.Fatalf("expected expired_capped (max 5) at day 14, got %+v", stCapped)
	}
	if err := EvaluateLicenseNodeQuota(5, tok, pub, expires.Add(14*24*time.Hour)); !errors.Is(err, ErrLicenseNodeQuotaExceeded) {
		t.Fatalf("expected quota exceeded after grace window, got %v", err)
	}
}

func TestLicenseNodeRegistrationQuotaAndAdminStatusEndpoint(t *testing.T) {
	pub, priv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	baseNow := time.Date(2026, 12, 7, 12, 0, 0, 0, time.UTC)
	curNow := baseNow
	var clockMu sync.Mutex

	e := newOfflineTestEnv(t, nil)
	e.srv.LicenseVerifier().SetClockForTest(func() time.Time {
		clockMu.Lock()
		defer clockMu.Unlock()
		return curNow
	})

	// First registered user is admin; second is regular user.
	admin := registerTestUser(t, e, "lic_admin", "StrongPass123!")
	member := registerTestUser(t, e, "lic_member", "StrongPass123!")

	// Endpoint auth guards: unauth -> 401, non-admin -> 403, admin -> 200.
	if code := e.doJSON(http.MethodGet, "/api/v1/license/status", "", nil, nil); code != http.StatusUnauthorized {
		t.Fatalf("expected 401 unauthenticated, got %d", code)
	}
	if code := e.doJSON(http.MethodGet, "/api/v1/license/status", member.AccessToken, nil, nil); code != http.StatusForbidden {
		t.Fatalf("expected 403 non-admin, got %d", code)
	}

	var st LicenseStatus
	if code := e.doJSON(http.MethodGet, "/api/v1/license/status", admin.AccessToken, nil, &st); code != http.StatusOK {
		t.Fatalf("expected 200 admin license status, got %d", code)
	}
	if st.Tier != LicenseTierFreePersonal || st.EffectiveMaxNodes != 5 || st.ActiveNodes != 0 || st.RemainingNodes != 5 {
		t.Fatalf("unexpected default admin license status: %+v", st)
	}

	// Register 5 nodes on Free Personal -> all succeed.
	var firstNodeID string
	for i := 1; i <= 5; i++ {
		n, _, _ := registerSignedTestNode(t, e, admin.AccessToken, fmt.Sprintf("node-%d", i))
		if i == 1 {
			firstNodeID = n.ID
		}
	}

	// 6th new node blocked by Free Personal license cap (5).
	if code := e.doJSON(http.MethodPost, "/api/v1/nodes/register", admin.AccessToken, map[string]any{
		"name": "node-6-blocked",
	}, nil); code != http.StatusForbidden {
		t.Fatalf("expected 403 on 6th node under free tier, got %d", code)
	}

	// Re-registering/updating an existing node MUST still succeed when at cap!
	if code := e.doJSON(http.MethodPost, "/api/v1/nodes/register", admin.AccessToken, map[string]any{
		"nodeId": firstNodeID,
		"name":   "node-1-renamed",
	}, nil); code != http.StatusOK {
		t.Fatalf("expected 200 updating existing node at cap, got %d", code)
	}

	// Apply valid signed Team license (10 nodes, expires in 10 days).
	expires := baseNow.Add(10 * 24 * time.Hour)
	teamKey, err := SignLicense(LicensePayload{
		LicenseID:     "lic-team-live",
		Tier:          LicenseTierTeam,
		Subject:       "Self-Hosted Team",
		MaxNodes:      10,
		IssuedAtUnix:  baseNow.Unix(),
		ExpiresAtUnix: expires.Unix(),
	}, priv)
	if err != nil {
		t.Fatal(err)
	}
	e.srv.LicenseVerifier().SetLicense(teamKey, pub)

	// Register nodes 6 and 7 -> succeed under Team license.
	registerSignedTestNode(t, e, admin.AccessToken, "node-6")
	registerSignedTestNode(t, e, member.AccessToken, "node-7-member")

	if code := e.doJSON(http.MethodGet, "/api/v1/license/status", admin.AccessToken, nil, &st); code != http.StatusOK {
		t.Fatalf("GET /api/v1/license/status failed: %d", code)
	}
	if st.Tier != LicenseTierTeam || st.ActiveNodes != 7 || st.RemainingNodes != 3 || st.EffectiveMaxNodes != 10 {
		t.Fatalf("unexpected team license status: %+v", st)
	}

	// Move clock 5 days past expiry (inside 14-day grace period) -> warning shown, node 8 still allowed.
	clockMu.Lock()
	curNow = expires.Add(5 * 24 * time.Hour)
	clockMu.Unlock()
	registerSignedTestNode(t, e, admin.AccessToken, "node-8-grace")

	// Move clock 15 days past expiry (past 14-day grace window) -> new node 9 blocked, ALL 8 existing nodes preserved!
	clockMu.Lock()
	curNow = expires.Add(15 * 24 * time.Hour)
	clockMu.Unlock()
	if code := e.doJSON(http.MethodPost, "/api/v1/nodes/register", admin.AccessToken, map[string]any{
		"name": "node-9-capped",
	}, nil); code != http.StatusForbidden {
		t.Fatalf("expected 403 after license grace period expired, got %d", code)
	}

	var totalCount int64
	e.srv.db.Model(&NodeModel{}).Count(&totalCount)
	if totalCount != 8 {
		t.Fatalf("existing user nodes must NEVER be deleted on license expiry: got %d, want 8", totalCount)
	}
	if code := e.doJSON(http.MethodGet, "/api/v1/license/status", admin.AccessToken, nil, &st); code != http.StatusOK {
		t.Fatalf("GET /api/v1/license/status failed: %d", code)
	}
	// Intentionally reuse st to verify remainingNodes=0 is explicitly serialized (not omitted).
	if st.State != LicenseStateExpiredCapped || st.EffectiveMaxNodes != 5 || st.ActiveNodes != 8 || st.RemainingNodes != 0 {
		t.Fatalf("unexpected post-grace license status: %+v", st)
	}

	// Regression (#146 H4b): PoP-verified same-machineId replacement in expired_capped state (>5 nodes)
	// MUST succeed (net-zero count=8) and MUST NOT delete the existing node and return 403!
	replMachineID := proto.HashMachineID("darwin", "OVER-CAP-MACHINE-001")
	oldPub, oldPriv, _ := ed25519.GenerateKey(rand.Reader)
	e.srv.db.Model(&NodeModel{}).Where("id = ?", firstNodeID).Updates(map[string]any{
		"machine_id":   replMachineID,
		"public_key":   base64.StdEncoding.EncodeToString(oldPub),
		"key_verified": true,
	})
	_ = oldPriv
	newPub, newPriv, _ := ed25519.GenerateKey(rand.Reader)
	replReq := proto.RegisterNodeRequest{
		NodeID:    "node-1-rebuilt-overcap",
		MachineID: replMachineID,
		Name:      "node-1-rebuilt",
		Hostname:  "node-1.local",
		OSType:    "darwin",
		PublicKey: base64.StdEncoding.EncodeToString(newPub),
	}
	signedRepl, sErr := proto.SignRegisterNodeRequest(replReq, time.Now().UTC().Unix(), newPriv)
	if sErr != nil {
		t.Fatal(sErr)
	}
	replReq = signedRepl
	if code := e.doJSON(http.MethodPost, "/api/v1/nodes/register", admin.AccessToken, replReq, nil); code != http.StatusOK {
		t.Fatalf("expected 200 for net-zero PoP same-machineId replacement over expired cap, got %d", code)
	}
	e.srv.db.Model(&NodeModel{}).Count(&totalCount)
	if totalCount != 8 {
		t.Fatalf("expected node count preserved at 8 after over-cap replacement, got %d", totalCount)
	}

	// Regression (#146 Low): token length cap, int64 expiry overflow guard, and SetLicense nil clearing pubError.
	if _, err := VerifyLicense(strings.Repeat("a", maxLicenseTokenBytes+1)+".sig", pub); err == nil {
		t.Fatal("expected oversized license token rejected")
	}
	ovfTok, err := SignLicense(LicensePayload{
		LicenseID:     "lic-ovf",
		Tier:          LicenseTierEnterprise,
		Subject:       "Ovf",
		MaxNodes:      100,
		IssuedAtUnix:  1,
		ExpiresAtUnix: math.MaxInt64 - 10,
	}, priv)
	if err != nil {
		t.Fatal(err)
	}
	ovfSt := EvaluateLicenseStatus(ovfTok, pub, time.Unix(math.MaxInt64-5, 0).UTC())
	if ovfSt.State != LicenseStateExpiredGrace || ovfSt.GraceEndsAtUnix != math.MaxInt64 {
		t.Fatalf("expected overflow-safe expired_grace, got %+v", ovfSt)
	}
	badV := NewLicenseVerifier(ovfTok, "not-valid-base64-pubkey")
	badV.SetLicense(ovfTok, nil)
	if stNil := badV.Status(); strings.Contains(stNil.Error, "invalid license verifier") {
		t.Fatalf("expected stale pubError cleared when SetLicense(_, nil), got %q", stNil.Error)
	}
}

func TestLicenseNodeRegistrationConcurrentQuotaRace(t *testing.T) {
	e := newOfflineTestEnv(t, nil)
	admin := registerTestUser(t, e, "race_admin", "StrongPass123!")

	// Seed 3 nodes so exactly 2 slots remain under the default 5-node Free Personal cap.
	for i := 0; i < 3; i++ {
		registerSignedTestNode(t, e, admin.AccessToken, fmt.Sprintf("seed-%d", i))
	}

	const racers = 8
	var okCount, forbidCount, otherCount atomic.Int32
	start := make(chan struct{})
	var wg sync.WaitGroup
	for i := 0; i < racers; i++ {
		wg.Add(1)
		go func(idx int) {
			defer wg.Done()
			<-start
			code := e.doJSON(http.MethodPost, "/api/v1/nodes/register", admin.AccessToken, map[string]any{
				"name": fmt.Sprintf("racer-%d", idx),
			}, nil)
			switch code {
			case http.StatusOK:
				okCount.Add(1)
			case http.StatusForbidden:
				forbidCount.Add(1)
			default:
				otherCount.Add(1)
			}
		}(i)
	}
	close(start)
	wg.Wait()

	if okCount.Load() != 2 || forbidCount.Load() != racers-2 || otherCount.Load() != 0 {
		t.Fatalf("license quota TOCTOU race: ok=%d forbidden=%d other=%d", okCount.Load(), forbidCount.Load(), otherCount.Load())
	}
	var total int64
	e.srv.db.Model(&NodeModel{}).Count(&total)
	if total != DefaultFreePersonalMaxNodes {
		t.Fatalf("expected total nodes == %d, got %d", DefaultFreePersonalMaxNodes, total)
	}
}
