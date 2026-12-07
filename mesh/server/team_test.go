package server

import (
	"bytes"
	"crypto/ed25519"
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"math"
	"net/http"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"
	"unicode/utf8"

	"gorm.io/gorm"

	"sshmon/mesh/proto"
)

func signSlackTestRequest(secret string, ts int64, body []byte) (string, string) {
	tsStr := strconv.FormatInt(ts, 10)
	mac := hmac.New(sha256.New, []byte(secret))
	_, _ = mac.Write([]byte("v0:" + tsStr + ":"))
	_, _ = mac.Write(body)
	return tsStr, "v0=" + hex.EncodeToString(mac.Sum(nil))
}

func signLinearTestRequest(secret string, body []byte) string {
	mac := hmac.New(sha256.New, []byte(secret))
	_, _ = mac.Write(body)
	return hex.EncodeToString(mac.Sum(nil))
}

func doRawHTTP(t *testing.T, e *testEnv, method, path, token string, body []byte, headers map[string]string) (*http.Response, []byte) {
	t.Helper()
	var r io.Reader
	if body != nil {
		r = bytes.NewReader(body)
	}
	req, err := http.NewRequest(method, e.baseURL+path, r)
	if err != nil {
		t.Fatalf("new request %s %s: %v", method, path, err)
	}
	if token != "" {
		req.Header.Set("Authorization", "Bearer "+token)
	}
	if body != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	for k, v := range headers {
		req.Header.Set(k, v)
	}
	resp, err := e.httpCli.Do(req)
	if err != nil {
		t.Fatalf("do request %s %s: %v", method, path, err)
	}
	defer resp.Body.Close()
	raw, err := io.ReadAll(resp.Body)
	if err != nil {
		t.Fatalf("read response %s %s: %v", method, path, err)
	}
	return resp, raw
}

func installTestLicenseTier(t *testing.T, srv *Server, tier string, now time.Time, expiresAt time.Time) {
	t.Helper()
	pub, priv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatalf("generate license key: %v", err)
	}
	issuedAt := now.Add(-48 * time.Hour)
	var expUnix int64
	if !expiresAt.IsZero() {
		expUnix = expiresAt.Unix()
		if !expiresAt.After(issuedAt) {
			issuedAt = expiresAt.Add(-48 * time.Hour)
		}
	}
	tok, err := SignLicense(LicensePayload{
		LicenseID:     "lic-" + tier,
		Tier:          tier,
		Subject:       "team-tests@example.com",
		MaxNodes:      100,
		IssuedAtUnix:  issuedAt.Unix(),
		ExpiresAtUnix: expUnix,
	}, priv)
	if err != nil {
		t.Fatalf("sign license: %v", err)
	}
	srv.LicenseVerifier().SetClockForTest(func() time.Time { return now })
	srv.LicenseVerifier().SetLicense(tok, pub)
}

func TestTeamRBACLifecycleAndSoleOwnerProtection(t *testing.T) {
	e := newOfflineTestEnv(t, func(cfg *Config) {
		cfg.AdminUser = "sysadmin"
		cfg.AdminPass = "AdminPass!12345"
	})
	now := time.UnixMilli(1_765_100_000_000).UTC()
	e.srv.SetClockForTest(func() time.Time { return now })

	// Verify permission matrix invariants (Tier C never delegated to any role).
	for _, r := range []string{TeamRoleOwner, TeamRoleAdmin, TeamRoleOperator, TeamRoleApprover, TeamRoleViewer} {
		perms := PermissionsForTeamRole(r)
		if !perms.CanReadTeam || perms.CanApproveTierC {
			t.Fatalf("unexpected permissions for role %s: %+v", r, perms)
		}
	}
	if !TeamRoleAtLeast(TeamRoleOwner, TeamRoleAdmin) || TeamRoleAtLeast(TeamRoleViewer, TeamRoleApprover) {
		t.Fatalf("unexpected role hierarchy comparison")
	}

	var adminAuth proto.AuthResponse
	if code := e.doJSON(http.MethodPost, "/api/v1/auth/login", "", proto.AuthRequest{
		Username: "sysadmin",
		Password: "AdminPass!12345",
	}, &adminAuth); code != http.StatusOK {
		t.Fatalf("admin login failed: %d", code)
	}

	aliceTok, aliceID := registerSnippetTestUser(t, e, "alice-team", "StrongPass!1234")
	bobTok, bobID := registerSnippetTestUser(t, e, "bob-team", "StrongPass!1234")
	carolTok, _ := registerSnippetTestUser(t, e, "carol-team", "StrongPass!1234")
	daveTok, _ := registerSnippetTestUser(t, e, "dave-team", "StrongPass!1234")
	eveTok, _ := registerSnippetTestUser(t, e, "eve-team", "StrongPass!1234")
	_, disabledID := registerSnippetTestUser(t, e, "disabled-team", "StrongPass!1234")
	_ = e.srv.db.Model(&UserModel{}).Where("id = ?", disabledID).Update("disabled", true).Error

	// Initial empty teams returns JSON array [] (not null).
	resp, raw := doRawHTTP(t, e, http.MethodGet, "/api/v1/teams", aliceTok, nil, nil)
	if resp.StatusCode != http.StatusOK || !strings.Contains(string(raw), `"teams":[]`) {
		t.Fatalf("expected empty teams array, got %d %s", resp.StatusCode, string(raw))
	}

	// Slug / name validation rejections.
	badPayloads := []map[string]string{
		{"name": "", "slug": "valid-slug"},
		{"name": strings.Repeat("a", 81), "slug": "valid-slug"},
		{"name": "Bad\nName", "slug": "valid-slug"},
		{"name": "Team", "slug": "a"},
		{"name": "Team", "slug": "Upper-Case"},
		{"name": "Team", "slug": "-leading"},
		{"name": "Team", "slug": "under_score"},
		{"name": "Team", "slug": strings.Repeat("a", 49)},
	}
	for _, bp := range badPayloads {
		if code := e.doJSON(http.MethodPost, "/api/v1/teams", aliceTok, bp, nil); code != http.StatusBadRequest {
			t.Fatalf("expected 400 for payload %+v, got %d", bp, code)
		}
	}
	// Trailing JSON token rejected.
	resp, _ = doRawHTTP(t, e, http.MethodPost, "/api/v1/teams", aliceTok, []byte(`{"name":"X","slug":"ok-slug"}{}`), nil)
	if resp.StatusCode != http.StatusBadRequest {
		t.Fatalf("expected 400 for trailing JSON, got %d", resp.StatusCode)
	}

	// Valid creation creates team + owner membership + genesis audit seq=1.
	var createResp struct {
		Team TeamSummary `json:"team"`
	}
	if code := e.doJSON(http.MethodPost, "/api/v1/teams", aliceTok, map[string]string{
		"name": "  Platform Eng  ",
		"slug": "platform-eng",
	}, &createResp); code != http.StatusCreated {
		t.Fatalf("POST /api/v1/teams expected 201, got %d", code)
	}
	team := createResp.Team
	if team.Name != "Platform Eng" || team.Slug != "platform-eng" || team.MyRole != TeamRoleOwner || team.MemberCount != 1 {
		t.Fatalf("unexpected team summary: %+v", team)
	}
	// Duplicate slug -> 409.
	if code := e.doJSON(http.MethodPost, "/api/v1/teams", bobTok, map[string]string{
		"name": "Other",
		"slug": "platform-eng",
	}, nil); code != http.StatusConflict {
		t.Fatalf("expected 409 on duplicate slug, got %d", code)
	}

	// Strict tenant isolation: non-member Bob and non-member global admin receive 404 everywhere.
	for _, tok := range []string{bobTok, adminAuth.AccessToken} {
		for _, tc := range []struct{ m, p string }{
			{http.MethodGet, "/api/v1/teams/" + team.ID + "/members"},
			{http.MethodPost, "/api/v1/teams/" + team.ID + "/members"},
			{http.MethodGet, "/api/v1/teams/" + team.ID + "/audit"},
			{http.MethodGet, "/api/v1/teams/" + team.ID + "/audit/verify"},
			{http.MethodGet, "/api/v1/teams/" + team.ID + "/audit/export"},
			{http.MethodGet, "/api/v1/teams/" + team.ID + "/connectors"},
		} {
			var body any
			if tc.m == http.MethodPost {
				body = map[string]string{"username": "carol-team", "role": "viewer"}
			}
			if code := e.doJSON(tc.m, tc.p, tok, body, nil); code != http.StatusNotFound {
				t.Fatalf("expected 404 tenant isolation on %s %s, got %d", tc.m, tc.p, code)
			}
		}
	}

	// Free Personal tier rejects 2nd seat with 402 Payment Required.
	if code := e.doJSON(http.MethodPost, "/api/v1/teams/"+team.ID+"/members", aliceTok, map[string]string{
		"username": "bob-team",
		"role":     "admin",
	}, nil); code != http.StatusPaymentRequired {
		t.Fatalf("expected 402 adding 2nd seat on free tier, got %d", code)
	}

	// Expired license beyond 14-day grace window also fails closed with 402.
	installTestLicenseTier(t, e.srv, LicenseTierTeam, now, now.Add(-15*24*time.Hour))
	if code := e.doJSON(http.MethodPost, "/api/v1/teams/"+team.ID+"/members", aliceTok, map[string]string{
		"username": "bob-team",
		"role":     "admin",
	}, nil); code != http.StatusPaymentRequired {
		t.Fatalf("expected 402 on expired_capped team license, got %d", code)
	}

	// Expired license inside 14-day grace window retains Team access.
	installTestLicenseTier(t, e.srv, LicenseTierTeam, now, now.Add(-2*24*time.Hour))
	if !e.srv.AllowsTeamFeatures() {
		t.Fatalf("expected AllowsTeamFeatures=true during 14-day grace window")
	}

	// Active team license allows adding members.
	installTestLicenseTier(t, e.srv, LicenseTierTeam, now, now.Add(30*24*time.Hour))
	var addBob struct {
		Member TeamMemberInfo `json:"member"`
	}
	if code := e.doJSON(http.MethodPost, "/api/v1/teams/"+team.ID+"/members", aliceTok, map[string]string{
		"username": "bob-team",
		"role":     "admin",
	}, &addBob); code != http.StatusCreated || addBob.Member.UserID != bobID || addBob.Member.Role != TeamRoleAdmin {
		t.Fatalf("expected 201 adding bob as admin, got %d %+v", code, addBob.Member)
	}

	// Non-existent user vs disabled user return identical 404 JSON body.
	rMissing, bMissing := doRawHTTP(t, e, http.MethodPost, "/api/v1/teams/"+team.ID+"/members", aliceTok,
		[]byte(`{"username":"does-not-exist","role":"viewer"}`), nil)
	rDisabled, bDisabled := doRawHTTP(t, e, http.MethodPost, "/api/v1/teams/"+team.ID+"/members", aliceTok,
		[]byte(`{"username":"disabled-team","role":"viewer"}`), nil)
	if rMissing.StatusCode != http.StatusNotFound || rDisabled.StatusCode != http.StatusNotFound || string(bMissing) != string(bDisabled) {
		t.Fatalf("expected uniform 404 for missing/disabled users, got %d:%s vs %d:%s",
			rMissing.StatusCode, string(bMissing), rDisabled.StatusCode, string(bDisabled))
	}

	// Duplicate member -> 409.
	if code := e.doJSON(http.MethodPost, "/api/v1/teams/"+team.ID+"/members", aliceTok, map[string]string{
		"username": "bob-team",
		"role":     "viewer",
	}, nil); code != http.StatusConflict {
		t.Fatalf("expected 409 on duplicate member, got %d", code)
	}

	// Admin Bob CANNOT grant admin or owner, CAN grant operator/viewer/approver.
	for _, forbiddenRole := range []string{TeamRoleAdmin, TeamRoleOwner} {
		if code := e.doJSON(http.MethodPost, "/api/v1/teams/"+team.ID+"/members", bobTok, map[string]string{
			"username": "carol-team",
			"role":     forbiddenRole,
		}, nil); code != http.StatusForbidden {
			t.Fatalf("admin should be forbidden from granting %s, got %d", forbiddenRole, code)
		}
	}
	var addCarol, addDave, addEve struct {
		Member TeamMemberInfo `json:"member"`
	}
	if code := e.doJSON(http.MethodPost, "/api/v1/teams/"+team.ID+"/members", bobTok, map[string]string{
		"username": "carol-team", "role": "operator",
	}, &addCarol); code != http.StatusCreated {
		t.Fatalf("admin add operator failed: %d", code)
	}
	if code := e.doJSON(http.MethodPost, "/api/v1/teams/"+team.ID+"/members", bobTok, map[string]string{
		"username": "dave-team", "role": "viewer",
	}, &addDave); code != http.StatusCreated {
		t.Fatalf("admin add viewer failed: %d", code)
	}
	if code := e.doJSON(http.MethodPost, "/api/v1/teams/"+team.ID+"/members", bobTok, map[string]string{
		"username": "eve-team", "role": "approver",
	}, &addEve); code != http.StatusCreated {
		t.Fatalf("admin add approver failed: %d", code)
	}

	// Operator / viewer / approver cannot manage members.
	for _, lowTok := range []string{carolTok, daveTok, eveTok} {
		if code := e.doJSON(http.MethodPatch, "/api/v1/teams/"+team.ID+"/members/"+addDave.Member.ID, lowTok,
			map[string]string{"role": "operator"}, nil); code != http.StatusForbidden {
			t.Fatalf("expected 403 for non-admin member patch, got %d", code)
		}
		if code := e.doJSON(http.MethodDelete, "/api/v1/teams/"+team.ID+"/members/"+addDave.Member.ID, lowTok, nil, nil); code != http.StatusForbidden {
			t.Fatalf("expected 403 for non-admin member delete, got %d", code)
		}
	}

	// Locate Alice's member ID.
	var listMembers struct {
		Members []TeamMemberInfo `json:"members"`
	}
	if code := e.doJSON(http.MethodGet, "/api/v1/teams/"+team.ID+"/members", daveTok, nil, &listMembers); code != http.StatusOK || len(listMembers.Members) != 5 {
		t.Fatalf("expected 5 members visible to viewer, got %d len=%d", code, len(listMembers.Members))
	}
	var aliceMemberID string
	for _, m := range listMembers.Members {
		if m.UserID == aliceID {
			aliceMemberID = m.ID
		}
	}

	// Admin Bob cannot modify/remove owner Alice or promote viewer Dave to admin/owner.
	if code := e.doJSON(http.MethodPatch, "/api/v1/teams/"+team.ID+"/members/"+aliceMemberID, bobTok,
		map[string]string{"role": "viewer"}, nil); code != http.StatusForbidden {
		t.Fatalf("admin must not modify owner, got %d", code)
	}
	if code := e.doJSON(http.MethodDelete, "/api/v1/teams/"+team.ID+"/members/"+aliceMemberID, bobTok, nil, nil); code != http.StatusForbidden {
		t.Fatalf("admin must not remove owner, got %d", code)
	}
	if code := e.doJSON(http.MethodPatch, "/api/v1/teams/"+team.ID+"/members/"+addDave.Member.ID, bobTok,
		map[string]string{"role": "admin"}, nil); code != http.StatusForbidden {
		t.Fatalf("admin must not promote viewer to admin, got %d", code)
	}
	// Admin Bob CAN adjust Carol operator -> approver and remove Eve.
	if code := e.doJSON(http.MethodPatch, "/api/v1/teams/"+team.ID+"/members/"+addCarol.Member.ID, bobTok,
		map[string]string{"role": "approver"}, nil); code != http.StatusOK {
		t.Fatalf("admin should modify operator->approver, got %d", code)
	}
	if code := e.doJSON(http.MethodDelete, "/api/v1/teams/"+team.ID+"/members/"+addEve.Member.ID, bobTok, nil, nil); code != http.StatusOK {
		t.Fatalf("admin should remove approver, got %d", code)
	}

	// Sole owner Alice cannot demote or remove herself.
	if code := e.doJSON(http.MethodPatch, "/api/v1/teams/"+team.ID+"/members/"+aliceMemberID, aliceTok,
		map[string]string{"role": "admin"}, nil); code != http.StatusConflict {
		t.Fatalf("sole owner demotion must return 409, got %d", code)
	}
	if code := e.doJSON(http.MethodDelete, "/api/v1/teams/"+team.ID+"/members/"+aliceMemberID, aliceTok, nil, nil); code != http.StatusConflict {
		t.Fatalf("sole owner deletion must return 409, got %d", code)
	}

	// Promote Bob to co-owner, then race Alice & Bob simultaneously demoting each other:
	// transactional locking must allow EXACTLY one demotion so >= 1 owner always survives!
	if code := e.doJSON(http.MethodPatch, "/api/v1/teams/"+team.ID+"/members/"+addBob.Member.ID, aliceTok,
		map[string]string{"role": "owner"}, nil); code != http.StatusOK {
		t.Fatalf("promote bob to owner failed: %d", code)
	}
	var okCount, conflictCount atomic.Int32
	var wg sync.WaitGroup
	wg.Add(2)
	go func() {
		defer wg.Done()
		c := e.doJSON(http.MethodPatch, "/api/v1/teams/"+team.ID+"/members/"+addBob.Member.ID, aliceTok,
			map[string]string{"role": "admin"}, nil)
		if c == http.StatusOK {
			okCount.Add(1)
		} else if c == http.StatusConflict {
			conflictCount.Add(1)
		}
	}()
	go func() {
		defer wg.Done()
		c := e.doJSON(http.MethodPatch, "/api/v1/teams/"+team.ID+"/members/"+aliceMemberID, bobTok,
			map[string]string{"role": "admin"}, nil)
		if c == http.StatusOK {
			okCount.Add(1)
		} else if c == http.StatusConflict {
			conflictCount.Add(1)
		}
	}()
	wg.Wait()
	var remainingOwners int64
	_ = e.srv.db.Model(&TeamMemberModel{}).Where("team_id = ? AND role = ?", team.ID, TeamRoleOwner).Count(&remainingOwners).Error
	if remainingOwners < 1 || okCount.Load() != 1 || conflictCount.Load() != 1 {
		// Note: if one demoted the other first, the second request sees caller role=admin and returns 403!
		if remainingOwners != 1 || okCount.Load() != 1 {
			t.Fatalf("concurrent owner demotion violated sole-owner invariant: remaining=%d ok=%d conflict=%d",
				remainingOwners, okCount.Load(), conflictCount.Load())
		}
	}

	// GET /api/v1/teams shows accurate memberCount (4 left after Eve removed).
	var myTeams struct {
		Teams []TeamSummary `json:"teams"`
	}
	if code := e.doJSON(http.MethodGet, "/api/v1/teams", aliceTok, nil, &myTeams); code != http.StatusOK || len(myTeams.Teams) != 1 || myTeams.Teams[0].MemberCount != 4 {
		t.Fatalf("unexpected alice teams: %d %+v", code, myTeams.Teams)
	}
}

func TestAuditChainVerifyTamperGapExportAndConcurrency(t *testing.T) {
	e := newOfflineTestEnv(t, nil)
	now := time.UnixMilli(1_765_200_000_000).UTC()
	e.srv.SetClockForTest(func() time.Time { return now })
	installTestLicenseTier(t, e.srv, LicenseTierEnterprise, now, time.Time{})

	aliceTok, aliceID := registerSnippetTestUser(t, e, "alice-audit", "StrongPass!1234")
	viewerTok, _ := registerSnippetTestUser(t, e, "viewer-audit", "StrongPass!1234")

	var createResp struct {
		Team TeamSummary `json:"team"`
	}
	if code := e.doJSON(http.MethodPost, "/api/v1/teams", aliceTok, map[string]string{
		"name": "Audit <Ops> & Sec",
		"slug": "audit-ops",
	}, &createResp); code != http.StatusCreated {
		t.Fatalf("create team failed: %d", code)
	}
	teamID := createResp.Team.ID

	if code := e.doJSON(http.MethodPost, "/api/v1/teams/"+teamID+"/members", aliceTok, map[string]string{
		"username": "viewer-audit", "role": "viewer",
	}, nil); code != http.StatusCreated {
		t.Fatalf("add viewer failed: %d", code)
	}

	// Verify secret redaction & <= 1024 UTF-8 byte boundary clamp with CJK text.
	longCJK := "日志 <tag> & token=sk-live-secret1234567890 " + strings.Repeat("审计", 400)
	redacted := redactTeamAuditSummary(longCJK)
	if len(redacted) > maxAuditSummaryBytes || !utf8.ValidString(redacted) {
		t.Fatalf("redacted summary invalid UTF-8 or >1024B: len=%d valid=%v", len(redacted), utf8.ValidString(redacted))
	}
	if strings.Contains(redacted, "sk-live-secret") {
		t.Fatalf("secret leaked in audit summary: %s", redacted)
	}

	// Concurrent audit appends (20 goroutines) must serialize with zero seq collisions or forks.
	const workers = 20
	var wg sync.WaitGroup
	errCh := make(chan error, workers)
	for i := 0; i < workers; i++ {
		wg.Add(1)
		go func(idx int) {
			defer wg.Done()
			err := e.srv.db.Transaction(func(tx *gorm.DB) error {
				if err := lockTeamRowForUpdate(tx, teamID); err != nil {
					return err
				}
				_, err := appendTeamAuditLogTx(tx, teamAuditInput{
					TeamID:        teamID,
					ActorUserID:   aliceID,
					ActorUsername: "alice-audit",
					Action:        "custom.event",
					TargetType:    "session",
					TargetID:      fmt.Sprintf("sess-%02d", idx),
					Summary:       fmt.Sprintf("Concurrent event #%d <ok> & Bearer secretToken987654321", idx),
					Now:           now.Add(time.Duration(idx) * time.Millisecond),
				})
				return err
			})
			if err != nil {
				errCh <- err
			}
		}(i)
	}
	wg.Wait()
	close(errCh)
	for err := range errCh {
		t.Fatalf("concurrent audit append failed: %v", err)
	}

	expectedTotal := 2 + workers // team.created + member.added + 20 concurrent events
	var verifyRes AuditChainVerifyResult
	if code := e.doJSON(http.MethodGet, "/api/v1/teams/"+teamID+"/audit/verify", viewerTok, nil, &verifyRes); code != http.StatusOK {
		t.Fatalf("audit verify expected 200, got %d", code)
	}
	if !verifyRes.Valid || verifyRes.CheckedCount != expectedTotal || verifyRes.HeadSeq != int64(expectedTotal) ||
		verifyRes.FirstBrokenSeq != 0 || verifyRes.Error != "" || len(verifyRes.HeadHash) != 64 {
		t.Fatalf("unexpected verify result: %+v", verifyRes)
	}

	// Pagination & filters.
	var page1 struct {
		Entries       []TeamAuditEntryInfo `json:"entries"`
		NextBeforeSeq int64                `json:"nextBeforeSeq"`
	}
	if code := e.doJSON(http.MethodGet, "/api/v1/teams/"+teamID+"/audit?action=custom.event&actor=alice-audit&limit=5", viewerTok, nil, &page1); code != http.StatusOK {
		t.Fatalf("audit page1 failed: %d", code)
	}
	if len(page1.Entries) != 5 || page1.NextBeforeSeq == 0 {
		t.Fatalf("unexpected page1: len=%d next=%d", len(page1.Entries), page1.NextBeforeSeq)
	}
	for _, entry := range page1.Entries {
		if strings.Contains(entry.SummaryRedacted, "secretToken987654321") {
			t.Fatalf("audit entry leaked Bearer token: %s", entry.SummaryRedacted)
		}
	}

	// NDJSON export: viewer -> 403, owner -> 200 with exact headers and independently verifiable hashes.
	rDenied, _ := doRawHTTP(t, e, http.MethodGet, "/api/v1/teams/"+teamID+"/audit/export", viewerTok, nil, nil)
	if rDenied.StatusCode != http.StatusForbidden {
		t.Fatalf("viewer audit export expected 403, got %d", rDenied.StatusCode)
	}
	rExp, rawExp := doRawHTTP(t, e, http.MethodGet, "/api/v1/teams/"+teamID+"/audit/export?limit=5000", aliceTok, nil, nil)
	if rExp.StatusCode != http.StatusOK {
		t.Fatalf("owner audit export expected 200, got %d", rExp.StatusCode)
	}
	if ct := rExp.Header.Get("Content-Type"); ct != "application/x-ndjson" {
		t.Fatalf("unexpected Content-Type: %q", ct)
	}
	if cd := rExp.Header.Get("Content-Disposition"); cd != `attachment; filename="airtty-audit.ndjson"` {
		t.Fatalf("unexpected Content-Disposition: %q", cd)
	}
	if nosniff := rExp.Header.Get("X-Content-Type-Options"); nosniff != "nosniff" {
		t.Fatalf("expected X-Content-Type-Options: nosniff, got %q", nosniff)
	}
	lines := strings.Split(strings.TrimSuffix(string(rawExp), "\n"), "\n")
	if len(lines) != expectedTotal {
		t.Fatalf("expected %d NDJSON lines, got %d", expectedTotal, len(lines))
	}
	prev := AuditGenesisPrevHash
	for i, line := range lines {
		var ent TeamAuditEntryInfo
		if err := json.Unmarshal([]byte(line), &ent); err != nil {
			t.Fatalf("invalid NDJSON line %d: %v", i, err)
		}
		if ent.Seq != int64(i+1) || ent.PrevHash != prev {
			t.Fatalf("NDJSON chain broken at line %d: seq=%d prev=%s", i, ent.Seq, ent.PrevHash)
		}
		recomputed, err := ComputeTeamAuditEntryHash(
			ent.TeamID, ent.Seq, ent.ActorUserID, ent.Action,
			ent.TargetType, ent.TargetID, ent.SummaryRedacted, ent.CreatedAtUnixMs, ent.PrevHash,
		)
		if err != nil || recomputed != ent.EntryHash {
			t.Fatalf("NDJSON canonical hash mismatch at seq %d", ent.Seq)
		}
		prev = ent.EntryHash
	}

	// Tamper detection: mutate summary_redacted at seq=3.
	var origSeq3 TeamAuditLogModel
	if err := e.srv.db.First(&origSeq3, "team_id = ? AND seq = ?", teamID, 3).Error; err != nil {
		t.Fatal(err)
	}
	_ = e.srv.db.Model(&TeamAuditLogModel{}).Where("id = ?", origSeq3.ID).Update("summary_redacted", "tampered").Error
	verifyRes = AuditChainVerifyResult{}
	if code := e.doJSON(http.MethodGet, "/api/v1/teams/"+teamID+"/audit/verify", aliceTok, nil, &verifyRes); code != http.StatusOK {
		t.Fatalf("verify expected 200, got %d", code)
	}
	if verifyRes.Valid || verifyRes.FirstBrokenSeq != 3 || verifyRes.Error == "" {
		t.Fatalf("expected broken hash at seq 3, got %+v", verifyRes)
	}
	_ = e.srv.db.Model(&TeamAuditLogModel{}).Where("id = ?", origSeq3.ID).Update("summary_redacted", origSeq3.SummaryRedacted).Error

	// Tamper detection: mutate prev_hash at seq=4.
	var origSeq4 TeamAuditLogModel
	if err := e.srv.db.First(&origSeq4, "team_id = ? AND seq = ?", teamID, 4).Error; err != nil {
		t.Fatal(err)
	}
	_ = e.srv.db.Model(&TeamAuditLogModel{}).Where("id = ?", origSeq4.ID).Update("prev_hash", strings.Repeat("f", 64)).Error
	verifyRes = AuditChainVerifyResult{}
	_ = e.doJSON(http.MethodGet, "/api/v1/teams/"+teamID+"/audit/verify", aliceTok, nil, &verifyRes)
	if verifyRes.Valid || verifyRes.FirstBrokenSeq != 4 {
		t.Fatalf("expected broken prevHash at seq 4, got %+v", verifyRes)
	}
	_ = e.srv.db.Model(&TeamAuditLogModel{}).Where("id = ?", origSeq4.ID).Update("prev_hash", origSeq4.PrevHash).Error

	// Gap detection: delete seq=2.
	_ = e.srv.db.Delete(&TeamAuditLogModel{}, "team_id = ? AND seq = ?", teamID, 2).Error
	verifyRes = AuditChainVerifyResult{}
	_ = e.doJSON(http.MethodGet, "/api/v1/teams/"+teamID+"/audit/verify", aliceTok, nil, &verifyRes)
	if verifyRes.Valid || verifyRes.FirstBrokenSeq != 2 {
		t.Fatalf("expected sequence gap at seq 2, got %+v", verifyRes)
	}
}

func TestShareCollabModesTierCInvariantAndEnumerationGuard(t *testing.T) {
	e := newOfflineTestEnv(t, nil)
	now := time.UnixMilli(1_765_300_000_000).UTC()
	e.srv.SetClockForTest(func() time.Time { return now })

	aliceTok, _ := registerSnippetTestUser(t, e, "alice-share", "StrongPass!1234")
	bobTok, _ := registerSnippetTestUser(t, e, "bob-share", "StrongPass!1234")
	carolTok, _ := registerSnippetTestUser(t, e, "carol-share", "StrongPass!1234")

	// Alice owns one team so share collab updates auto-log into her team audit chain.
	var teamResp struct {
		Team TeamSummary `json:"team"`
	}
	if code := e.doJSON(http.MethodPost, "/api/v1/teams", aliceTok, map[string]string{
		"name": "Alice Org", "slug": "alice-org",
	}, &teamResp); code != http.StatusCreated {
		t.Fatalf("create team failed: %d", code)
	}

	node, _, _ := registerSignedTestNode(t, e, aliceTok, "alice-box")
	var sc proto.ShareCodeInfo
	if code := e.doJSON(http.MethodPost, "/api/v1/shares", aliceTok, proto.CreateShareRequest{
		NodeID:       node.ID,
		AllowHostPTY: true,
	}, &sc); code != http.StatusOK {
		t.Fatalf("create share failed: %d", code)
	}
	var grant proto.ShareGrantInfo
	if code := e.doJSON(http.MethodPost, "/api/v1/shares/redeem", bobTok, proto.RedeemShareRequest{
		Code: sc.Code,
	}, &grant); code != http.StatusOK {
		t.Fatalf("bob redeem share failed: %d", code)
	}

	// Default when unset: readonly_spectate, all false.
	var collab ShareCollabInfo
	if code := e.doJSON(http.MethodGet, "/api/v1/shares/"+sc.ID+"/collab", aliceTok, nil, &collab); code != http.StatusOK {
		t.Fatalf("GET default collab failed: %d", code)
	}
	if collab.ShareID != sc.ID || collab.Mode != ShareCollabModeReadonlySpectate ||
		collab.AllowApprovalTierA || collab.AllowApprovalTierB || collab.AllowApprovalTierC || collab.UpdatedAtUnixMs != 0 {
		t.Fatalf("unexpected default collab: %+v", collab)
	}

	// Grantee Bob can read (200), cannot modify (403).
	if code := e.doJSON(http.MethodGet, "/api/v1/shares/"+sc.ID+"/collab", bobTok, nil, &collab); code != http.StatusOK {
		t.Fatalf("grantee GET collab expected 200, got %d", code)
	}
	if code := e.doJSON(http.MethodPut, "/api/v1/shares/"+sc.ID+"/collab", bobTok, map[string]any{
		"mode": "collab_approve", "allowApprovalTierA": true,
	}, nil); code != http.StatusForbidden {
		t.Fatalf("grantee PUT collab expected 403, got %d", code)
	}

	// Outsider Carol gets 404 on BOTH GET and PUT (no enumeration).
	if code := e.doJSON(http.MethodGet, "/api/v1/shares/"+sc.ID+"/collab", carolTok, nil, nil); code != http.StatusNotFound {
		t.Fatalf("outsider GET collab expected 404, got %d", code)
	}
	if code := e.doJSON(http.MethodPut, "/api/v1/shares/"+sc.ID+"/collab", carolTok, map[string]any{
		"mode": "readonly_spectate",
	}, nil); code != http.StatusNotFound {
		t.Fatalf("outsider PUT collab expected 404, got %d", code)
	}

	// N8 non-overridable Tier C: reject allowApprovalTierC=true with 400 in both modes.
	for _, mode := range []string{ShareCollabModeCollabApprove, ShareCollabModeReadonlySpectate} {
		if code := e.doJSON(http.MethodPut, "/api/v1/shares/"+sc.ID+"/collab", aliceTok, map[string]any{
			"mode":               mode,
			"allowApprovalTierC": true,
		}, nil); code != http.StatusBadRequest {
			t.Fatalf("expected 400 when allowApprovalTierC=true in mode %s, got %d", mode, code)
		}
	}

	// Enable collab_approve for Tier A & B; Tier C remains false.
	if code := e.doJSON(http.MethodPut, "/api/v1/shares/"+sc.ID+"/collab", aliceTok, map[string]any{
		"mode":               ShareCollabModeCollabApprove,
		"allowApprovalTierA": true,
		"allowApprovalTierB": true,
		"allowApprovalTierC": false,
	}, &collab); code != http.StatusOK {
		t.Fatalf("PUT collab_approve failed: %d", code)
	}
	if collab.Mode != ShareCollabModeCollabApprove || !collab.AllowApprovalTierA || !collab.AllowApprovalTierB || collab.AllowApprovalTierC || collab.UpdatedAtUnixMs != now.UnixMilli() {
		t.Fatalf("unexpected collab_approve result: %+v", collab)
	}

	// Switching to readonly_spectate forces Tier A & B to false even when requested true.
	if code := e.doJSON(http.MethodPut, "/api/v1/shares/"+sc.ID+"/collab", aliceTok, map[string]any{
		"mode":               ShareCollabModeReadonlySpectate,
		"allowApprovalTierA": true,
		"allowApprovalTierB": true,
	}, &collab); code != http.StatusOK {
		t.Fatalf("PUT readonly_spectate failed: %d", code)
	}
	if collab.Mode != ShareCollabModeReadonlySpectate || collab.AllowApprovalTierA || collab.AllowApprovalTierB || collab.AllowApprovalTierC {
		t.Fatalf("readonly_spectate must force tier A/B/C false, got %+v", collab)
	}

	// Verify audit trail captured share.collab_updated and hash chain stays valid.
	var auditResp struct {
		Entries []TeamAuditEntryInfo `json:"entries"`
	}
	if code := e.doJSON(http.MethodGet, "/api/v1/teams/"+teamResp.Team.ID+"/audit?action=share.collab_updated", aliceTok, nil, &auditResp); code != http.StatusOK || len(auditResp.Entries) != 2 {
		t.Fatalf("expected 2 share.collab_updated audit entries, got %d len=%d", code, len(auditResp.Entries))
	}

	// Revoke Bob's grant -> Bob now gets 404 on GET.
	if code := e.doJSON(http.MethodPost, "/api/v1/grants/"+grant.ID+"/revoke", aliceTok, nil, nil); code != http.StatusOK {
		t.Fatalf("revoke grant failed: %d", code)
	}
	if code := e.doJSON(http.MethodGet, "/api/v1/shares/"+sc.ID+"/collab", bobTok, nil, nil); code != http.StatusNotFound {
		t.Fatalf("revoked grantee GET collab expected 404, got %d", code)
	}
}

func TestRelayRegionRegistrySortingSSRFAndLicenseGate(t *testing.T) {
	e := newOfflineTestEnv(t, func(cfg *Config) {
		cfg.AdminUser = "relayadmin"
		cfg.AdminPass = "AdminPass!12345"
	})
	now := time.UnixMilli(1_765_400_000_000).UTC()
	e.srv.SetClockForTest(func() time.Time { return now })

	var adminAuth proto.AuthResponse
	if code := e.doJSON(http.MethodPost, "/api/v1/auth/login", "", proto.AuthRequest{
		Username: "relayadmin",
		Password: "AdminPass!12345",
	}, &adminAuth); code != http.StatusOK {
		t.Fatalf("admin login failed: %d", code)
	}
	userTok, _ := registerSnippetTestUser(t, e, "plain-user", "StrongPass!1234")

	// Non-admin blocked on admin relay routes.
	if code := e.doJSON(http.MethodGet, "/api/v1/admin/relays", userTok, nil, nil); code != http.StatusForbidden {
		t.Fatalf("expected 403 non-admin GET admin relays, got %d", code)
	}
	if code := e.doJSON(http.MethodPost, "/api/v1/admin/relays", userTok, map[string]any{
		"regionCode": "us-west", "endpointUrl": "https://us-west.relay.example.com",
	}, nil); code != http.StatusForbidden {
		t.Fatalf("expected 403 non-admin POST admin relays, got %d", code)
	}

	// SSRF & input validation rejection matrix.
	badRelays := []map[string]any{
		{"regionCode": "US-West", "endpointUrl": "https://us-west.relay.example.com"},
		{"regionCode": "1bad", "endpointUrl": "https://us-west.relay.example.com"},
		{"regionCode": "a", "endpointUrl": "https://us-west.relay.example.com"},
		{"regionCode": "us-west", "endpointUrl": "http://us-west.relay.example.com"},
		{"regionCode": "us-west", "endpointUrl": "ws://us-west.relay.example.com/relay"},
		{"regionCode": "us-west", "endpointUrl": "https://user:pass@us-west.relay.example.com"},
		{"regionCode": "us-west", "endpointUrl": "https://us-west.relay.example.com#frag"},
		{"regionCode": "us-west", "endpointUrl": "https://127.0.0.1/relay"},
		{"regionCode": "us-west", "endpointUrl": "https://localhost/relay"},
		{"regionCode": "us-west", "endpointUrl": "https://sub.localhost/relay"},
		{"regionCode": "us-west", "endpointUrl": "https://[::1]/relay"},
		{"regionCode": "us-west", "endpointUrl": "https://[::ffff:127.0.0.1]/relay"},
		{"regionCode": "us-west", "endpointUrl": "https://10.0.0.1/relay"},
		{"regionCode": "us-west", "endpointUrl": "https://172.16.5.4/relay"},
		{"regionCode": "us-west", "endpointUrl": "https://192.168.1.10/relay"},
		{"regionCode": "us-west", "endpointUrl": "https://[fd00::1]/relay"},
		{"regionCode": "us-west", "endpointUrl": "https://169.254.169.254/latest/meta-data/"},
		{"regionCode": "us-west", "endpointUrl": "https://[fe80::1]/relay"},
		{"regionCode": "us-west", "endpointUrl": "https://metadata.google.internal/"},
		{"regionCode": "us-west", "endpointUrl": "https://100.64.0.1/relay"},
		{"regionCode": "us-west", "endpointUrl": "https://0.0.0.0/relay"},
		{"regionCode": "us-west", "endpointUrl": "https://2130706433/relay"},
		{"regionCode": "us-west", "endpointUrl": "https://0x7f000001/relay"},
		{"regionCode": "us-west", "endpointUrl": "https://0177.0.0.1/relay"},
		{"regionCode": "us-west", "endpointUrl": "https://us-west.relay.example.com", "udpRelayHost": "127.0.0.1"},
		{"regionCode": "us-west", "endpointUrl": "https://us-west.relay.example.com", "udpRelayHost": "10.1.2.3"},
		{"regionCode": "us-west", "endpointUrl": "https://us-west.relay.example.com", "udpRelayPort": 65536},
		{"regionCode": "us-west", "endpointUrl": "https://us-west.relay.example.com", "udpRelayPort": -1},
		{"regionCode": "us-west", "endpointUrl": "https://us-west.relay.example.com", "weight": 0},
		{"regionCode": "us-west", "endpointUrl": "https://us-west.relay.example.com", "weight": 1001},
	}
	for _, br := range badRelays {
		if code := e.doJSON(http.MethodPost, "/api/v1/admin/relays", adminAuth.AccessToken, br, nil); code != http.StatusBadRequest {
			t.Fatalf("expected 400 for bad relay %+v, got %d", br, code)
		}
	}

	// 1st region succeeds on Free tier.
	var r1 struct {
		Relay RelayRegionInfo `json:"relay"`
	}
	if code := e.doJSON(http.MethodPost, "/api/v1/admin/relays", adminAuth.AccessToken, map[string]any{
		"regionCode":   "us-west",
		"displayName":  "US West",
		"endpointUrl":  "wss://us-west.relay.example.com/relay",
		"udpRelayHost": "us-west.relay.example.com",
		"udpRelayPort": 3480,
		"weight":       100,
		"healthy":      true,
		"rttMsHint":    40,
	}, &r1); code != http.StatusCreated {
		t.Fatalf("1st relay registration failed: %d", code)
	}

	// 2nd region blocked with 402 on Free tier.
	if code := e.doJSON(http.MethodPost, "/api/v1/admin/relays", adminAuth.AccessToken, map[string]any{
		"regionCode":  "eu-central",
		"endpointUrl": "https://eu-central.relay.example.com",
		"weight":      200,
	}, nil); code != http.StatusPaymentRequired {
		t.Fatalf("expected 402 for 2nd relay on free tier, got %d", code)
	}

	// Unlock with Team license and register additional regions to verify deterministic ordering.
	installTestLicenseTier(t, e.srv, LicenseTierTeam, now, now.Add(30*24*time.Hour))

	// Duplicate regionCode -> 409.
	if code := e.doJSON(http.MethodPost, "/api/v1/admin/relays", adminAuth.AccessToken, map[string]any{
		"regionCode":  "us-west",
		"endpointUrl": "https://us-west-2.relay.example.com",
	}, nil); code != http.StatusConflict {
		t.Fatalf("expected 409 duplicate regionCode, got %d", code)
	}

	extra := []map[string]any{
		{"regionCode": "sa-east", "endpointUrl": "https://down.relay.example.com", "weight": 999, "healthy": false, "rttMsHint": 1},
		{"regionCode": "eu-central", "endpointUrl": "https://eu.relay.example.com", "weight": 200, "healthy": true, "rttMsHint": 50},
		{"regionCode": "ap-northeast", "endpointUrl": "https://ap.relay.example.com", "weight": 100, "healthy": true, "rttMsHint": 20},
		{"regionCode": "ca-central", "endpointUrl": "https://ca.relay.example.com", "weight": 100, "rttMsHint": 40},
	}
	for _, item := range extra {
		if code := e.doJSON(http.MethodPost, "/api/v1/admin/relays", adminAuth.AccessToken, item, nil); code != http.StatusCreated {
			t.Fatalf("register relay %v failed: %d", item["regionCode"], code)
		}
	}

	var recResp struct {
		Relays []RelayRegionInfo `json:"relays"`
	}
	if code := e.doJSON(http.MethodGet, "/api/v1/relays/recommended", userTok, nil, &recResp); code != http.StatusOK {
		t.Fatalf("GET recommended relays failed: %d", code)
	}
	// Expected order: healthy DESC, weight DESC, rttMsHint ASC, regionCode ASC.
	wantOrder := []string{"eu-central", "ap-northeast", "ca-central", "us-west", "sa-east"}
	if len(recResp.Relays) != len(wantOrder) {
		t.Fatalf("expected %d relays, got %d", len(wantOrder), len(recResp.Relays))
	}
	for i, want := range wantOrder {
		if recResp.Relays[i].RegionCode != want {
			t.Fatalf("sort position %d: want %s, got %s (%+v)", i, want, recResp.Relays[i].RegionCode, recResp.Relays)
		}
	}

	// Delete relay and verify 404 on second delete.
	if code := e.doJSON(http.MethodDelete, "/api/v1/admin/relays/"+r1.Relay.ID, adminAuth.AccessToken, nil, nil); code != http.StatusOK {
		t.Fatalf("delete relay failed: %d", code)
	}
	if code := e.doJSON(http.MethodDelete, "/api/v1/admin/relays/"+r1.Relay.ID, adminAuth.AccessToken, nil, nil); code != http.StatusNotFound {
		t.Fatalf("second delete expected 404, got %d", code)
	}
}

func TestConnectorSlackAndLinearSecurityAndAudit(t *testing.T) {
	e := newOfflineTestEnv(t, nil)
	now := time.UnixMilli(1_765_500_000_000).UTC()
	e.srv.SetClockForTest(func() time.Time { return now })
	installTestLicenseTier(t, e.srv, LicenseTierTeam, now, now.Add(30*24*time.Hour))

	aliceTok, _ := registerSnippetTestUser(t, e, "alice-conn", "StrongPass!1234")
	viewerTok, _ := registerSnippetTestUser(t, e, "viewer-conn", "StrongPass!1234")

	var createResp struct {
		Team TeamSummary `json:"team"`
	}
	if code := e.doJSON(http.MethodPost, "/api/v1/teams", aliceTok, map[string]string{
		"name": "Conn Ops", "slug": "conn-ops",
	}, &createResp); code != http.StatusCreated {
		t.Fatalf("create team failed: %d", code)
	}
	teamID := createResp.Team.ID
	if code := e.doJSON(http.MethodPost, "/api/v1/teams/"+teamID+"/members", aliceTok, map[string]string{
		"username": "viewer-conn", "role": "viewer",
	}, nil); code != http.StatusCreated {
		t.Fatalf("add viewer failed: %d", code)
	}

	// Create a pending DecisionGate to confirm Slack/Linear NEVER mutate or approve gates.
	if code := e.doJSON(http.MethodPost, "/api/v1/gates", aliceTok, GateCreateRequest{
		ID:       "gate-conn-1",
		RunID:    "run-conn-1",
		Question: "Deploy production?",
	}, nil); code != http.StatusCreated {
		t.Fatalf("create gate failed: %d", code)
	}

	// Default connector list shows slack & linear unconfigured.
	var listConn struct {
		Connectors []TeamConnectorStatusInfo `json:"connectors"`
	}
	if code := e.doJSON(http.MethodGet, "/api/v1/teams/"+teamID+"/connectors", viewerTok, nil, &listConn); code != http.StatusOK || len(listConn.Connectors) != 2 {
		t.Fatalf("GET connectors failed: %d %+v", code, listConn.Connectors)
	}
	if listConn.Connectors[0].Configured || listConn.Connectors[1].Configured {
		t.Fatalf("expected unconfigured connectors initially: %+v", listConn.Connectors)
	}

	// Viewer forbidden from setting secret; invalid provider / short / too-long secret rejected.
	if code := e.doJSON(http.MethodPut, "/api/v1/teams/"+teamID+"/connectors/slack/secret", viewerTok, map[string]string{
		"signingSecret": "0123456789abcdef0123",
	}, nil); code != http.StatusForbidden {
		t.Fatalf("viewer put secret expected 403, got %d", code)
	}
	if code := e.doJSON(http.MethodPut, "/api/v1/teams/"+teamID+"/connectors/discord/secret", aliceTok, map[string]string{
		"signingSecret": "0123456789abcdef0123",
	}, nil); code != http.StatusBadRequest {
		t.Fatalf("invalid provider expected 400, got %d", code)
	}
	for _, badSec := range []string{"short", strings.Repeat(" ", 20), strings.Repeat("x", 513), "0123456789\nabcdef"} {
		if code := e.doJSON(http.MethodPut, "/api/v1/teams/"+teamID+"/connectors/slack/secret", aliceTok, map[string]string{
			"signingSecret": badSec,
		}, nil); code != http.StatusBadRequest {
			t.Fatalf("expected 400 for invalid signingSecret len=%d, got %d", len(badSec), code)
		}
	}

	// Configure Slack & Linear secrets and verify encrypted at rest + never returned in GET.
	const slackSecret = "slack-signing-secret-super-secret-012345"
	const linearSecret = "linear-signing-secret-super-secret-67890"
	if code := e.doJSON(http.MethodPut, "/api/v1/teams/"+teamID+"/connectors/slack/secret", aliceTok, map[string]string{
		"signingSecret": slackSecret,
	}, nil); code != http.StatusOK {
		t.Fatalf("put slack secret failed: %d", code)
	}
	if code := e.doJSON(http.MethodPut, "/api/v1/teams/"+teamID+"/connectors/linear/secret", aliceTok, map[string]string{
		"signingSecret": linearSecret,
	}, nil); code != http.StatusOK {
		t.Fatalf("put linear secret failed: %d", code)
	}

	var dbSlack TeamConnectorSecretModel
	if err := e.srv.db.First(&dbSlack, "team_id = ? AND provider = ?", teamID, "slack").Error; err != nil {
		t.Fatal(err)
	}
	if strings.Contains(dbSlack.SigningSecret, slackSecret) || !strings.HasPrefix(dbSlack.SigningSecret, connectorSecretEncPref) {
		t.Fatalf("slack secret must be sealed at rest, got %q", dbSlack.SigningSecret)
	}
	// Cross-team AAD swap must fail GCM verification.
	if _, err := e.srv.openConnectorSecret("other-team", "slack", dbSlack.SigningSecret); err == nil {
		t.Fatalf("expected cross-team AAD decryption failure")
	}

	_, rawConn := doRawHTTP(t, e, http.MethodGet, "/api/v1/teams/"+teamID+"/connectors", aliceTok, nil, nil)
	if strings.Contains(string(rawConn), slackSecret) || strings.Contains(string(rawConn), linearSecret) {
		t.Fatalf("GET /connectors leaked plaintext secret: %s", string(rawConn))
	}

	// ---- Slack Events ----
	challengeBody := []byte(`{"type":"url_verification","challenge":"verify-token-xyz"}`)
	// Unknown team vs bad sig must return uniform 401 and NEVER echo challenge.
	rUnk, bUnk := doRawHTTP(t, e, http.MethodPost, "/api/v1/connectors/slack/events/nonexistent-team", "", challengeBody, map[string]string{
		"X-Slack-Request-Timestamp": strconv.FormatInt(now.Unix(), 10),
		"X-Slack-Signature":         "v0=" + strings.Repeat("0", 64),
	})
	rBad, bBad := doRawHTTP(t, e, http.MethodPost, "/api/v1/connectors/slack/events/"+teamID, "", challengeBody, map[string]string{
		"X-Slack-Request-Timestamp": strconv.FormatInt(now.Unix(), 10),
		"X-Slack-Signature":         "v0=" + strings.Repeat("0", 64),
	})
	if rUnk.StatusCode != http.StatusUnauthorized || rBad.StatusCode != http.StatusUnauthorized ||
		string(bUnk) != string(bBad) || strings.Contains(string(bBad), "verify-token-xyz") {
		t.Fatalf("slack bad/unknown sig leaked info or challenge: %d:%s vs %d:%s",
			rUnk.StatusCode, string(bUnk), rBad.StatusCode, string(bBad))
	}

	// Stale Slack timestamp (> 300s skew) -> 401.
	staleTS, staleSig := signSlackTestRequest(slackSecret, now.Unix()-301, challengeBody)
	rStale, _ := doRawHTTP(t, e, http.MethodPost, "/api/v1/connectors/slack/events/"+teamID, "", challengeBody, map[string]string{
		"X-Slack-Request-Timestamp": staleTS,
		"X-Slack-Signature":         staleSig,
	})
	if rStale.StatusCode != http.StatusUnauthorized {
		t.Fatalf("stale slack timestamp expected 401, got %d", rStale.StatusCode)
	}

	// Valid Slack url_verification -> 200 echoes challenge.
	okTS, okSig := signSlackTestRequest(slackSecret, now.Unix(), challengeBody)
	rCh, bCh := doRawHTTP(t, e, http.MethodPost, "/api/v1/connectors/slack/events/"+teamID, "", challengeBody, map[string]string{
		"X-Slack-Request-Timestamp": okTS,
		"X-Slack-Signature":         okSig,
	})
	if rCh.StatusCode != http.StatusOK || !strings.Contains(string(bCh), `"challenge":"verify-token-xyz"`) {
		t.Fatalf("valid slack challenge failed: %d %s", rCh.StatusCode, string(bCh))
	}

	// Valid Slack event_callback with embedded API token -> redacted in audit log.
	evBody := []byte(`{"type":"event_callback","event_id":"Ev12345","event":{"type":"app_mention","channel":"C123","text":"@airtty triage token=sk-live-secret1234567890"}}`)
	evTS, evSig := signSlackTestRequest(slackSecret, now.Unix(), evBody)
	rEv, _ := doRawHTTP(t, e, http.MethodPost, "/api/v1/connectors/slack/events/"+teamID, "", evBody, map[string]string{
		"X-Slack-Request-Timestamp": evTS,
		"X-Slack-Signature":         evSig,
	})
	if rEv.StatusCode != http.StatusOK {
		t.Fatalf("valid slack event expected 200, got %d", rEv.StatusCode)
	}
	// Replay same event_id -> 409.
	rDup, _ := doRawHTTP(t, e, http.MethodPost, "/api/v1/connectors/slack/events/"+teamID, "", evBody, map[string]string{
		"X-Slack-Request-Timestamp": evTS,
		"X-Slack-Signature":         evSig,
	})
	if rDup.StatusCode != http.StatusConflict {
		t.Fatalf("replayed slack event expected 409, got %d", rDup.StatusCode)
	}

	// Approval bypass attempt via Slack -> 403 and gate remains pending!
	bypassBody := []byte(`{"type":"block_actions","event_id":"EvBypass1","action":"approve_gate","text":"approve gate-conn-1"}`)
	bpTS, bpSig := signSlackTestRequest(slackSecret, now.Unix(), bypassBody)
	rBP, _ := doRawHTTP(t, e, http.MethodPost, "/api/v1/connectors/slack/events/"+teamID, "", bypassBody, map[string]string{
		"X-Slack-Request-Timestamp": bpTS,
		"X-Slack-Signature":         bpSig,
	})
	if rBP.StatusCode != http.StatusForbidden {
		t.Fatalf("slack approval bypass expected 403, got %d", rBP.StatusCode)
	}

	// Oversized Slack body (> 256 KiB) -> 413.
	bigBody := bytes.Repeat([]byte("a"), maxConnectorBodyBytes+1)
	rBig, _ := doRawHTTP(t, e, http.MethodPost, "/api/v1/connectors/slack/events/"+teamID, "", bigBody, nil)
	if rBig.StatusCode != http.StatusRequestEntityTooLarge {
		t.Fatalf("oversized slack payload expected 413, got %d", rBig.StatusCode)
	}

	// ---- Linear Webhooks ----
	linBody := []byte(fmt.Sprintf(`{"action":"create","type":"Comment","webhookTimestamp":%d,"data":{"identifier":"ENG-42","body":"@airtty triage Bearer supersecrettoken99999"}}`, now.UnixMilli()))
	// Unknown team vs wrong sig -> uniform 401.
	rlUnk, blUnk := doRawHTTP(t, e, http.MethodPost, "/api/v1/connectors/linear/webhook/no-such-team", "", linBody, map[string]string{
		"Linear-Signature": strings.Repeat("a", 64),
	})
	rlBad, blBad := doRawHTTP(t, e, http.MethodPost, "/api/v1/connectors/linear/webhook/"+teamID, "", linBody, map[string]string{
		"Linear-Signature": strings.Repeat("a", 64),
	})
	if rlUnk.StatusCode != http.StatusUnauthorized || rlBad.StatusCode != http.StatusUnauthorized || string(blUnk) != string(blBad) {
		t.Fatalf("linear bad/unknown sig expected uniform 401, got %d:%s vs %d:%s",
			rlUnk.StatusCode, string(blUnk), rlBad.StatusCode, string(blBad))
	}

	// Valid sig + stale webhookTimestamp (> 300s) -> 401.
	staleLin := []byte(fmt.Sprintf(`{"action":"create","type":"Issue","webhookTimestamp":%d}`, now.Add(-301*time.Second).UnixMilli()))
	rLStale, _ := doRawHTTP(t, e, http.MethodPost, "/api/v1/connectors/linear/webhook/"+teamID, "", staleLin, map[string]string{
		"Linear-Signature": signLinearTestRequest(linearSecret, staleLin),
	})
	if rLStale.StatusCode != http.StatusUnauthorized {
		t.Fatalf("stale linear timestamp expected 401, got %d", rLStale.StatusCode)
	}

	// Valid sig + fresh webhookTimestamp (ms) -> 202 Accepted.
	rLin, _ := doRawHTTP(t, e, http.MethodPost, "/api/v1/connectors/linear/webhook/"+teamID, "", linBody, map[string]string{
		"Linear-Signature": signLinearTestRequest(linearSecret, linBody),
		"Linear-Delivery":  "lin-deliv-1",
	})
	if rLin.StatusCode != http.StatusAccepted {
		t.Fatalf("valid linear webhook expected 202, got %d", rLin.StatusCode)
	}
	// Duplicate Linear-Delivery -> 409.
	rLinDup, _ := doRawHTTP(t, e, http.MethodPost, "/api/v1/connectors/linear/webhook/"+teamID, "", linBody, map[string]string{
		"Linear-Signature": signLinearTestRequest(linearSecret, linBody),
		"Linear-Delivery":  "lin-deliv-1",
	})
	if rLinDup.StatusCode != http.StatusConflict {
		t.Fatalf("duplicate linear delivery expected 409, got %d", rLinDup.StatusCode)
	}

	// Valid sig + fresh webhookTimestamp (seconds) -> 202 Accepted.
	linSecBody := []byte(fmt.Sprintf(`{"action":"update","type":"Issue","webhookTimestamp":%d,"data":{"identifier":"ENG-43","title":"High CPU"}}`, now.Unix()))
	rLinSec, _ := doRawHTTP(t, e, http.MethodPost, "/api/v1/connectors/linear/webhook/"+teamID, "", linSecBody, map[string]string{
		"Linear-Signature": signLinearTestRequest(linearSecret, linSecBody),
	})
	if rLinSec.StatusCode != http.StatusAccepted {
		t.Fatalf("valid linear webhook (sec) expected 202, got %d", rLinSec.StatusCode)
	}

	// Approval bypass attempt via Linear -> 403.
	linBypass := []byte(fmt.Sprintf(`{"action":"approve_gate","type":"DecisionGate","webhookTimestamp":%d}`, now.UnixMilli()))
	rLBypass, _ := doRawHTTP(t, e, http.MethodPost, "/api/v1/connectors/linear/webhook/"+teamID, "", linBypass, map[string]string{
		"Linear-Signature": signLinearTestRequest(linearSecret, linBypass),
	})
	if rLBypass.StatusCode != http.StatusForbidden {
		t.Fatalf("linear approval bypass expected 403, got %d", rLBypass.StatusCode)
	}

	// Oversized Linear body (> 256 KiB) -> 413.
	rLBig, _ := doRawHTTP(t, e, http.MethodPost, "/api/v1/connectors/linear/webhook/"+teamID, "", bigBody, nil)
	if rLBig.StatusCode != http.StatusRequestEntityTooLarge {
		t.Fatalf("oversized linear payload expected 413, got %d", rLBig.StatusCode)
	}

	// Confirm gate-conn-1 is still untouched & pending.
	var gate DecisionGateModel
	if err := e.srv.db.First(&gate, "id = ?", "gate-conn-1").Error; err != nil || gate.Status != "pending" {
		t.Fatalf("decision gate should remain pending, err=%v status=%s", err, gate.Status)
	}

	// Confirm secrets never appear in any audit log entry, and hash chain is completely valid.
	var allAudit struct {
		Entries []TeamAuditEntryInfo `json:"entries"`
	}
	if code := e.doJSON(http.MethodGet, "/api/v1/teams/"+teamID+"/audit?limit=100", aliceTok, nil, &allAudit); code != http.StatusOK {
		t.Fatalf("list audit failed: %d", code)
	}
	for _, ent := range allAudit.Entries {
		for _, forbidden := range []string{slackSecret, linearSecret, "sk-live-secret", "supersecrettoken99999"} {
			if strings.Contains(ent.SummaryRedacted, forbidden) {
				t.Fatalf("audit entry %d leaked %q: %s", ent.Seq, forbidden, ent.SummaryRedacted)
			}
		}
	}
	// Verify final audit chain passes, then add tests for reviewer #260 fixes below.
	var verify AuditChainVerifyResult
	if code := e.doJSON(http.MethodGet, "/api/v1/teams/"+teamID+"/audit/verify", aliceTok, nil, &verify); code != http.StatusOK || !verify.Valid {
		t.Fatalf("expected valid audit chain after connector events, got %d %+v", code, verify)
	}
}

func TestTeamCaseSensitiveIDGuardsAndDeadlockRetry(t *testing.T) {
	e := newOfflineTestEnv(t, func(cfg *Config) {
		cfg.AdminUser = "caseadmin"
		cfg.AdminPass = "AdminPass!12345"
	})
	now := time.UnixMilli(1_765_600_000_000).UTC()
	e.srv.SetClockForTest(func() time.Time { return now })
	installTestLicenseTier(t, e.srv, LicenseTierTeam, now, now.Add(30*24*time.Hour))

	// LicenseStatus state guard: free_default state must fail closed even if tier field is mutated.
	if (LicenseStatus{Valid: true, Tier: LicenseTierTeam, State: LicenseStateFreeDefault}).AllowsTeamFeatures() {
		t.Fatalf("expected AllowsTeamFeatures=false for unexpected free_default state")
	}

	// absInt64Diff overflow safety with math.MinInt64 / pre-1970 timestamps.
	if got := absInt64Diff(math.MinInt64, 1); got != uint64(math.MaxInt64)+2 {
		t.Fatalf("absInt64Diff overflow: got %d", got)
	}

	// Verify runSerializedTeamTx retries Error 1213 & audit seq unique conflicts, but not httpStatusError.
	attempts := 0
	err := runSerializedTeamTx(e.srv.db, func(tx *gorm.DB) error {
		attempts++
		if attempts < 3 {
			return errors.New("Error 1213 (40001): Deadlock found when trying to get lock; try restarting transaction")
		}
		return nil
	})
	if err != nil || attempts != 3 {
		t.Fatalf("expected deadlock retry to succeed on attempt 3, err=%v attempts=%d", err, attempts)
	}
	attempts = 0
	err = runSerializedTeamTx(e.srv.db, func(tx *gorm.DB) error {
		attempts++
		return &httpStatusError{code: http.StatusConflict, message: "already exists"}
	})
	if err == nil || attempts != 1 {
		t.Fatalf("expected httpStatusError not retried, err=%v attempts=%d", err, attempts)
	}

	// Simulate MySQL utf8mb4_0900_ai_ci case-insensitive matching via SQLite COLLATE NOCASE tables
	// to prove every Go exact-ID guard rejects uppercase UUID lookups at runtime.
	nocaseDB, err := OpenDB("sqlite", ":memory:")
	if err != nil {
		t.Fatalf("open nocase sqlite: %v", err)
	}
	defer closeGormDB(nocaseDB)
	stmts := []string{
		`DROP TABLE teams`,
		`CREATE TABLE teams (id varchar(64) PRIMARY KEY COLLATE NOCASE, name varchar(128) NOT NULL, slug varchar(64) NOT NULL, created_by_user_id varchar(64) NOT NULL, created_at_ms integer NOT NULL, created_at datetime NOT NULL, updated_at datetime NOT NULL)`,
		`DROP TABLE team_members`,
		`CREATE TABLE team_members (id varchar(64) PRIMARY KEY COLLATE NOCASE, team_id varchar(64) NOT NULL COLLATE NOCASE, user_id varchar(64) NOT NULL COLLATE NOCASE, role varchar(32) NOT NULL, added_by_user_id varchar(64) NOT NULL, created_at_ms integer NOT NULL, created_at datetime NOT NULL, updated_at datetime NOT NULL)`,
		`DROP TABLE team_audit_logs`,
		`CREATE TABLE team_audit_logs (id varchar(64) PRIMARY KEY COLLATE NOCASE, team_id varchar(64) NOT NULL COLLATE NOCASE, seq integer NOT NULL, actor_user_id varchar(64) NOT NULL, actor_username varchar(64) NOT NULL DEFAULT '', action varchar(64) NOT NULL, target_type varchar(64) NOT NULL DEFAULT '', target_id varchar(64) NOT NULL DEFAULT '', summary_redacted varchar(1024) NOT NULL DEFAULT '', prev_hash varchar(64) NOT NULL, entry_hash varchar(64) NOT NULL, created_at_ms integer NOT NULL, created_at datetime NOT NULL)`,
		`DROP TABLE team_connector_secrets`,
		`CREATE TABLE team_connector_secrets (id varchar(64) PRIMARY KEY COLLATE NOCASE, team_id varchar(64) NOT NULL COLLATE NOCASE, provider varchar(32) NOT NULL COLLATE NOCASE, signing_secret varchar(1024) NOT NULL, last_event_at_ms integer NOT NULL DEFAULT 0, last_status varchar(64) NOT NULL DEFAULT '', created_at datetime NOT NULL, updated_at datetime NOT NULL)`,
		`DROP TABLE share_codes`,
		`CREATE TABLE share_codes (id varchar(64) PRIMARY KEY COLLATE NOCASE, code varchar(32) NOT NULL, node_id varchar(64) NOT NULL, owner_user_id varchar(64) NOT NULL COLLATE NOCASE, note varchar(512), allow_host_metrics boolean NOT NULL DEFAULT false, allow_host_pty boolean NOT NULL DEFAULT false, allow_host_ssh boolean NOT NULL DEFAULT false, host_ssh_port integer NOT NULL DEFAULT 0, allow_local_forwards boolean NOT NULL DEFAULT false, local_forward_ports_json text, subnet_policy_json text, max_uses integer NOT NULL DEFAULT 0, used_count integer NOT NULL DEFAULT 0, max_sessions integer NOT NULL DEFAULT 0, expires_at datetime, revoked_at datetime, created_at datetime NOT NULL, updated_at datetime NOT NULL)`,
		`DROP TABLE relay_regions`,
		`CREATE TABLE relay_regions (id varchar(64) PRIMARY KEY COLLATE NOCASE, region_code varchar(64) NOT NULL COLLATE NOCASE, display_name varchar(128) NOT NULL, endpoint_url varchar(512) NOT NULL, udp_relay_host varchar(191) NOT NULL DEFAULT '', udp_relay_port integer NOT NULL DEFAULT 0, weight integer NOT NULL DEFAULT 100, healthy boolean NOT NULL DEFAULT false, active_sessions integer NOT NULL DEFAULT 0, rtt_ms_hint integer NOT NULL DEFAULT 0, updated_at_ms integer NOT NULL, created_at datetime NOT NULL, updated_at datetime NOT NULL)`,
	}
	for _, st := range stmts {
		if err := nocaseDB.Exec(st).Error; err != nil {
			t.Fatalf("exec %q: %v", st, err)
		}
	}
	lowerTeamID := "aaaaaaaa-1111-2222-3333-bbbbbbbbbbbb"
	upperTeamID := strings.ToUpper(lowerTeamID)
	lowerUserID := "cccccccc-1111-2222-3333-dddddddddddd"
	upperUserID := strings.ToUpper(lowerUserID)
	if err := nocaseDB.Create(&TeamModel{
		ID: lowerTeamID, Name: "Case Team", Slug: "case-team",
		CreatedByUserID: lowerUserID, CreatedAtMs: now.UnixMilli(), CreatedAt: now, UpdatedAt: now,
	}).Error; err != nil {
		t.Fatal(err)
	}
	if err := nocaseDB.Create(&TeamMemberModel{
		ID: "mem-lower-1", TeamID: lowerTeamID, UserID: lowerUserID, Role: TeamRoleOwner,
		AddedByUserID: lowerUserID, CreatedAtMs: now.UnixMilli(), CreatedAt: now, UpdatedAt: now,
	}).Error; err != nil {
		t.Fatal(err)
	}
	if _, err := appendGenesisTeamAuditLogTx(nocaseDB, teamAuditInput{
		TeamID: lowerTeamID, ActorUserID: lowerUserID, ActorUsername: "alice",
		Action: "team.created", TargetType: "team", TargetID: lowerTeamID, Summary: "Created", Now: now,
	}); err != nil {
		t.Fatal(err)
	}
	sealed, err := e.srv.sealConnectorSecret(lowerTeamID, "slack", "0123456789abcdef012345")
	if err != nil {
		t.Fatal(err)
	}
	if err := nocaseDB.Create(&TeamConnectorSecretModel{
		ID: "cs-1", TeamID: lowerTeamID, Provider: "slack", SigningSecret: sealed, CreatedAt: now, UpdatedAt: now,
	}).Error; err != nil {
		t.Fatal(err)
	}

	// Uppercase teamId must fail exact case check on lockTeamRowForUpdate & requireTeamMemberTx.
	if err := lockTeamRowForUpdate(nocaseDB, upperTeamID); err == nil {
		t.Fatalf("lockTeamRowForUpdate must reject uppercase teamId under COLLATE NOCASE")
	}
	if _, err := requireTeamMemberTx(nocaseDB, upperTeamID, lowerUserID); err == nil {
		t.Fatalf("requireTeamMemberTx must reject uppercase teamId under COLLATE NOCASE")
	}
	if _, err := requireTeamMemberTx(nocaseDB, lowerTeamID, upperUserID); err == nil {
		t.Fatalf("requireTeamMemberTx must reject uppercase userId under COLLATE NOCASE")
	}

	// verifyTeamAuditChain must reject case-mismatched teamId and report firstBrokenSeq >= 1 for seq <= 0.
	vres, err := verifyTeamAuditChain(nocaseDB, upperTeamID)
	if err != nil || vres.Valid || vres.FirstBrokenSeq != 1 {
		t.Fatalf("verifyTeamAuditChain must flag teamId case mismatch: res=%+v err=%v", vres, err)
	}
	if err := nocaseDB.Model(&TeamAuditLogModel{}).Where("team_id = ?", lowerTeamID).Update("seq", 0).Error; err != nil {
		t.Fatal(err)
	}
	vres, err = verifyTeamAuditChain(nocaseDB, lowerTeamID)
	if err != nil || vres.Valid || vres.FirstBrokenSeq < 1 {
		t.Fatalf("verifyTeamAuditChain must report firstBrokenSeq >= 1 for seq <= 0: res=%+v err=%v", vres, err)
	}

	// loadConnectorSecret must reject uppercase teamId even under COLLATE NOCASE.
	tmpSrv := &Server{db: nocaseDB, readDB: nocaseDB, serverPrivKey: e.srv.serverPrivKey}
	if _, ok := tmpSrv.loadConnectorSecret(upperTeamID, "slack"); ok {
		t.Fatalf("loadConnectorSecret must reject uppercase teamId under COLLATE NOCASE")
	}
	if got, ok := tmpSrv.loadConnectorSecret(lowerTeamID, "slack"); !ok || got != "0123456789abcdef012345" {
		t.Fatalf("loadConnectorSecret failed for exact lowercase teamId: ok=%v", ok)
	}

	// Relay DELETE with uppercase ID must return 404 under HTTP stack.
	var adminAuth proto.AuthResponse
	_ = e.doJSON(http.MethodPost, "/api/v1/auth/login", "", proto.AuthRequest{
		Username: "caseadmin", Password: "AdminPass!12345",
	}, &adminAuth)
	var createdRelay struct {
		Relay RelayRegionInfo `json:"relay"`
	}
	if code := e.doJSON(http.MethodPost, "/api/v1/admin/relays", adminAuth.AccessToken, map[string]any{
		"regionCode": "us-east", "endpointUrl": "https://us-east.relay.example.com",
	}, &createdRelay); code != http.StatusCreated {
		t.Fatalf("create relay failed: %d", code)
	}
	if code := e.doJSON(http.MethodDelete, "/api/v1/admin/relays/"+strings.ToUpper(createdRelay.Relay.ID), adminAuth.AccessToken, nil, nil); code != http.StatusNotFound {
		t.Fatalf("expected 404 deleting relay with uppercase ID, got %d", code)
	}
}

func TestShareCollabRevokedAndExpiredShareCodes(t *testing.T) {
	e := newOfflineTestEnv(t, nil)
	now := time.UnixMilli(1_765_700_000_000).UTC()
	e.srv.SetClockForTest(func() time.Time { return now })

	aliceTok, _ := registerSnippetTestUser(t, e, "alice-exp", "StrongPass!1234")
	bobTok, bobID := registerSnippetTestUser(t, e, "bob-exp", "StrongPass!1234")
	node, _, _ := registerSignedTestNode(t, e, aliceTok, "alice-exp-node")

	// Share 1: mark ShareCodeModel.RevokedAt directly WITHOUT revoking ShareGrantModel (simulates un-cascaded grant).
	var scRev proto.ShareCodeInfo
	if code := e.doJSON(http.MethodPost, "/api/v1/shares", aliceTok, proto.CreateShareRequest{NodeID: node.ID}, &scRev); code != http.StatusOK {
		t.Fatalf("create share 1 failed: %d", code)
	}
	if code := e.doJSON(http.MethodPost, "/api/v1/shares/redeem", bobTok, proto.RedeemShareRequest{Code: scRev.Code}, nil); code != http.StatusOK {
		t.Fatalf("redeem share 1 failed: %d", code)
	}
	revTime := now.Add(-time.Minute)
	if err := e.srv.db.Model(&ShareCodeModel{}).Where("id = ?", scRev.ID).Update("revoked_at", &revTime).Error; err != nil {
		t.Fatal(err)
	}
	// Grantee gets 404 on BOTH GET and PUT despite non-revoked grant row.
	if code := e.doJSON(http.MethodGet, "/api/v1/shares/"+scRev.ID+"/collab", bobTok, nil, nil); code != http.StatusNotFound {
		t.Fatalf("grantee GET revoked share expected 404, got %d", code)
	}
	if code := e.doJSON(http.MethodPut, "/api/v1/shares/"+scRev.ID+"/collab", bobTok, map[string]any{
		"mode": ShareCollabModeCollabApprove,
	}, nil); code != http.StatusNotFound {
		t.Fatalf("grantee PUT revoked share expected 404, got %d", code)
	}
	// Owner can still inspect (200), but PUT is rejected with 410 Gone.
	if code := e.doJSON(http.MethodGet, "/api/v1/shares/"+scRev.ID+"/collab", aliceTok, nil, nil); code != http.StatusOK {
		t.Fatalf("owner GET revoked share expected 200, got %d", code)
	}
	if code := e.doJSON(http.MethodPut, "/api/v1/shares/"+scRev.ID+"/collab", aliceTok, map[string]any{
		"mode": ShareCollabModeCollabApprove, "allowApprovalTierA": true,
	}, nil); code != http.StatusGone {
		t.Fatalf("owner PUT revoked share expected 410 Gone, got %d", code)
	}

	// Share 2: expired ShareCodeModel with non-expired ShareGrantModel row.
	var scExp proto.ShareCodeInfo
	if code := e.doJSON(http.MethodPost, "/api/v1/shares", aliceTok, proto.CreateShareRequest{NodeID: node.ID}, &scExp); code != http.StatusOK {
		t.Fatalf("create share 2 failed: %d", code)
	}
	if code := e.doJSON(http.MethodPost, "/api/v1/shares/redeem", bobTok, proto.RedeemShareRequest{Code: scExp.Code}, nil); code != http.StatusOK {
		t.Fatalf("redeem share 2 failed: %d", code)
	}
	expTime := now.Add(-time.Second)
	if err := e.srv.db.Model(&ShareCodeModel{}).Where("id = ?", scExp.ID).Update("expires_at", &expTime).Error; err != nil {
		t.Fatal(err)
	}
	// Ensure grant still has NULL expires_at to confirm ShareCodeModel expiry itself is checked.
	_ = e.srv.db.Model(&ShareGrantModel{}).Where("share_code_id = ? AND grantee_user_id = ?", scExp.ID, bobID).Update("expires_at", nil).Error

	if code := e.doJSON(http.MethodGet, "/api/v1/shares/"+scExp.ID+"/collab", bobTok, nil, nil); code != http.StatusNotFound {
		t.Fatalf("grantee GET expired share expected 404, got %d", code)
	}
	if code := e.doJSON(http.MethodPut, "/api/v1/shares/"+scExp.ID+"/collab", bobTok, map[string]any{
		"mode": ShareCollabModeReadonlySpectate,
	}, nil); code != http.StatusNotFound {
		t.Fatalf("grantee PUT expired share expected 404, got %d", code)
	}
	if code := e.doJSON(http.MethodPut, "/api/v1/shares/"+scExp.ID+"/collab", aliceTok, map[string]any{
		"mode": ShareCollabModeCollabApprove,
	}, nil); code != http.StatusGone {
		t.Fatalf("owner PUT expired share expected 410 Gone, got %d", code)
	}
}

func TestRelayRegionExtendedSSRFMatrix(t *testing.T) {
	blockedURLs := []string{
		"https://000000000000000000000177.0.0.1/relay",
		"https://000000000000000000002130706433/relay",
		"https://relay.12345/relay",
		"https://relay.0x7f/relay",
		"https://[::127.0.0.1]/relay",
		"https://[::ffff:0:127.0.0.1]/relay",
		"https://[64:ff9b::127.0.0.1]/relay",
		"https://[64:ff9b:1::10.0.0.1]/relay",
		"https://[100::1]/relay",
		"https://[2001::1]/relay",
		"https://[2001:db8::1]/relay",
		"https://[2002:7f00:1::1]/relay",
		"https://[fec0::1]/relay",
		"https://198.18.0.1/relay",
		"https://192.0.2.1/relay",
		"https://198.51.100.1/relay",
		"https://203.0.113.1/relay",
		"https://mysql/relay",
		"https://redis/relay",
		"https://kubernetes/relay",
		"https://metadata.goog/computeMetadata/v1/",
		"https://api.default.svc/relay",
		"https://api.default.svc.cluster.local/relay",
		"https://router.lan/relay",
		"https://git.corp/relay",
		"https://portal.intranet/relay",
		"https://us-west.relay.example.com/relay?foo=bar",
		"https://us-west.relay.example.com/relay?",
		"https://us-west.relay.example.com/relay#",
	}
	for _, u := range blockedURLs {
		if _, err := ValidateRelayEndpointURL(u); err == nil {
			t.Fatalf("expected SSRF validator to reject %q", u)
		}
	}

	blockedHosts := []string{
		"[[2606:4700:4700::1111]",
		"[2606:4700:4700::1111]]",
		"[1.1.1.1]",
		"mysql",
		"metadata.goog",
		"::127.0.0.1",
		"64:ff9b::10.0.0.1",
		"000000000000000000000177.0.0.1",
	}
	for _, h := range blockedHosts {
		if _, err := validateRelayHost(h); err == nil {
			t.Fatalf("expected validateRelayHost to reject %q", h)
		}
	}

	allowedURLs := []string{
		"https://us-west.relay.example.com/relay",
		"wss://eu-central.relay.example.com:8443/relay",
		"https://1.1.1.1/relay",
		"https://[2606:4700:4700::1111]/relay",
	}
	for _, u := range allowedURLs {
		if _, err := ValidateRelayEndpointURL(u); err != nil {
			t.Fatalf("expected SSRF validator to allow %q, got error: %v", u, err)
		}
	}
	if norm, err := validateRelayHost("[2606:4700:4700::1111]"); err != nil || norm != "2606:4700:4700::1111" {
		t.Fatalf("expected valid bracketed public IPv6, got norm=%q err=%v", norm, err)
	}
}

func TestConnectorReplayBypassWithoutDeliveryHeadersAndWhitespaceTS(t *testing.T) {
	e := newOfflineTestEnv(t, nil)
	now := time.UnixMilli(1_765_800_000_000).UTC()
	e.srv.SetClockForTest(func() time.Time { return now })

	aliceTok, _ := registerSnippetTestUser(t, e, "alice-replay", "StrongPass!1234")
	var teamResp struct {
		Team TeamSummary `json:"team"`
	}
	if code := e.doJSON(http.MethodPost, "/api/v1/teams", aliceTok, map[string]string{
		"name": "Replay Ops", "slug": "replay-ops",
	}, &teamResp); code != http.StatusCreated {
		t.Fatalf("create team failed: %d", code)
	}
	teamID := teamResp.Team.ID

	const slackSec = "slack-replay-secret-0123456789abcd"
	const linearSec = "linear-replay-secret-0123456789abcd"
	_ = e.doJSON(http.MethodPut, "/api/v1/teams/"+teamID+"/connectors/slack/secret", aliceTok, map[string]string{"signingSecret": slackSec}, nil)
	_ = e.doJSON(http.MethodPut, "/api/v1/teams/"+teamID+"/connectors/linear/secret", aliceTok, map[string]string{"signingSecret": linearSec}, nil)

	// VerifySlackWebhookSignature rejects leading/trailing whitespace & future timestamps (>300s).
	sample := []byte(`{"type":"event_callback"}`)
	tsStr, sig := signSlackTestRequest(slackSec, now.Unix(), sample)
	if _, err := VerifySlackWebhookSignature(slackSec, " "+tsStr, sig, sample, now); err == nil {
		t.Fatalf("expected rejection of leading whitespace in rawTimestamp")
	}
	if _, err := VerifySlackWebhookSignature(slackSec, tsStr+" ", sig, sample, now); err == nil {
		t.Fatalf("expected rejection of trailing whitespace in rawTimestamp")
	}
	futTS, futSig := signSlackTestRequest(slackSec, now.Unix()+301, sample)
	if _, err := VerifySlackWebhookSignature(slackSec, futTS, futSig, sample, now); err == nil {
		t.Fatalf("expected rejection of future Slack timestamp > 300s")
	}

	// Slack replay WITHOUT event_id must be blocked on 2nd delivery (409).
	noIDBody := []byte(`{"type":"event_callback","event":{"type":"message","text":"no event id"}}`)
	nTS, nSig := signSlackTestRequest(slackSec, now.Unix(), noIDBody)
	r1, _ := doRawHTTP(t, e, http.MethodPost, "/api/v1/connectors/slack/events/"+teamID, "", noIDBody, map[string]string{
		"X-Slack-Request-Timestamp": nTS,
		"X-Slack-Signature":         nSig,
	})
	if r1.StatusCode != http.StatusOK {
		t.Fatalf("first headerless slack event expected 200, got %d", r1.StatusCode)
	}
	r2, _ := doRawHTTP(t, e, http.MethodPost, "/api/v1/connectors/slack/events/"+teamID, "", noIDBody, map[string]string{
		"X-Slack-Request-Timestamp": nTS,
		"X-Slack-Signature":         nSig,
	})
	if r2.StatusCode != http.StatusConflict {
		t.Fatalf("replayed slack event without event_id expected 409, got %d", r2.StatusCode)
	}

	// Linear replay with STRIPPED or MUTATED unsigned Linear-Delivery header must be blocked (409).
	linBody := []byte(fmt.Sprintf(`{"action":"create","type":"Issue","webhookTimestamp":%d,"data":{"identifier":"ENG-99","title":"Replay test"}}`, now.UnixMilli()))
	linSig := signLinearTestRequest(linearSec, linBody)
	rl1, _ := doRawHTTP(t, e, http.MethodPost, "/api/v1/connectors/linear/webhook/"+teamID, "", linBody, map[string]string{
		"Linear-Signature": linSig,
		"Linear-Delivery":  "orig-deliv-1",
	})
	if rl1.StatusCode != http.StatusAccepted {
		t.Fatalf("first linear delivery expected 202, got %d", rl1.StatusCode)
	}
	// Stripped Linear-Delivery:
	rlStripped, _ := doRawHTTP(t, e, http.MethodPost, "/api/v1/connectors/linear/webhook/"+teamID, "", linBody, map[string]string{
		"Linear-Signature": linSig,
	})
	if rlStripped.StatusCode != http.StatusConflict {
		t.Fatalf("linear replay with stripped Linear-Delivery expected 409, got %d", rlStripped.StatusCode)
	}
	// Mutated Linear-Delivery:
	rlMutated, _ := doRawHTTP(t, e, http.MethodPost, "/api/v1/connectors/linear/webhook/"+teamID, "", linBody, map[string]string{
		"Linear-Signature": linSig,
		"Linear-Delivery":  "mutated-deliv-2",
	})
	if rlMutated.StatusCode != http.StatusConflict {
		t.Fatalf("linear replay with mutated Linear-Delivery expected 409, got %d", rlMutated.StatusCode)
	}
	// Distinct signed body without Linear-Delivery still accepted once, then rejected on replay.
	linBody2 := []byte(fmt.Sprintf(`{"action":"update","type":"Issue","webhookTimestamp":%d,"data":{"identifier":"ENG-100","title":"No header"}}`, now.UnixMilli()))
	linSig2 := signLinearTestRequest(linearSec, linBody2)
	rlNoHdr1, _ := doRawHTTP(t, e, http.MethodPost, "/api/v1/connectors/linear/webhook/"+teamID, "", linBody2, map[string]string{
		"Linear-Signature": linSig2,
	})
	rlNoHdr2, _ := doRawHTTP(t, e, http.MethodPost, "/api/v1/connectors/linear/webhook/"+teamID, "", linBody2, map[string]string{
		"Linear-Signature": linSig2,
	})
	if rlNoHdr1.StatusCode != http.StatusAccepted || rlNoHdr2.StatusCode != http.StatusConflict {
		t.Fatalf("headerless linear replay expected 202 then 409, got %d then %d", rlNoHdr1.StatusCode, rlNoHdr2.StatusCode)
	}
}
