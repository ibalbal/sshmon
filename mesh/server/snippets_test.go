package server

import (
	"bytes"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"strings"
	"testing"
	"time"

	"sshmon/mesh/proto"
)

func registerSnippetTestUser(t *testing.T, e *testEnv, username, password string) (token, userID string) {
	t.Helper()
	var resp proto.AuthResponse
	code := e.doJSON(http.MethodPost, "/api/v1/auth/register", "", map[string]string{
		"username": username,
		"password": password,
	}, &resp)
	if code != http.StatusOK && code != http.StatusCreated {
		t.Fatalf("register %s failed: HTTP %d", username, code)
	}
	return resp.AccessToken, resp.User.ID
}

func TestSnippetSyncIsolationAndWireSchema(t *testing.T) {
	e := newOfflineTestEnv(t, nil)
	fixedNow := time.UnixMilli(1_760_000_050_000).UTC()
	e.srv.SetClockForTest(func() time.Time { return fixedNow })

	// Unauthenticated requests fail closed with 401.
	if code := e.doJSON(http.MethodGet, "/api/v1/snippets", "", nil, nil); code != http.StatusUnauthorized {
		t.Fatalf("expected 401 for unauthenticated GET, got %d", code)
	}
	if code := e.doJSON(http.MethodPut, "/api/v1/snippets/sync", "", SnippetSyncRequest{}, nil); code != http.StatusUnauthorized {
		t.Fatalf("expected 401 for unauthenticated PUT, got %d", code)
	}

	aliceTok, _ := registerSnippetTestUser(t, e, "alice", "StrongPass!1234")
	bobTok, _ := registerSnippetTestUser(t, e, "bob", "StrongPass!5678")

	sharedBuiltInID := "10000000-0000-0000-0000-000000000101"

	var aliceSync SnippetSyncResponse
	code := e.doJSON(http.MethodPut, "/api/v1/snippets/sync", aliceTok, SnippetSyncRequest{
		Items: []SnippetSyncItem{
			{
				ID:              sharedBuiltInID,
				Title:           "Alice Docker Logs",
				CommandTemplate: "docker logs -f {{container}}",
				Category:        "Containers",
				Tags:            []string{"docker", "logs"},
				AutoExecute:     true,
				ServerScopeIDs:  []string{"srv-a1"},
				IsBuiltIn:       true,
				Version:         1,
				CreatedAtUnixMs: 1000,
				UpdatedAtUnixMs: 1000,
			},
			{
				ID:              "alice-only-2",
				Title:           "Alice Deploy Check",
				CommandTemplate: "kubectl get pods\nkubectl get svc",
				Category:        "Ops",
				Tags:            []string{"k8s"},
				AutoExecute:     false,
				ServerScopeIDs:  []string{},
				IsBuiltIn:       false,
				Version:         1,
				CreatedAtUnixMs: 2000,
				UpdatedAtUnixMs: 2500,
			},
		},
		Tombstones: []SnippetSyncTombstone{},
	}, &aliceSync)
	if code != http.StatusOK {
		t.Fatalf("alice sync status %d", code)
	}
	if aliceSync.AcceptedCount == nil || *aliceSync.AcceptedCount != 2 || aliceSync.ConflictCount == nil || *aliceSync.ConflictCount != 0 {
		t.Fatalf("unexpected sync counts: %+v", aliceSync)
	}
	if aliceSync.ServerTimeUnixMs != fixedNow.UnixMilli() {
		t.Fatalf("unexpected serverTimeUnixMs: %d", aliceSync.ServerTimeUnixMs)
	}

	// Bob syncs same snippet ID with different content: must not collide or leak.
	var bobSync SnippetSyncResponse
	code = e.doJSON(http.MethodPut, "/api/v1/snippets/sync", bobTok, SnippetSyncRequest{
		Items: []SnippetSyncItem{
			{
				ID:              sharedBuiltInID,
				Title:           "Bob Docker Logs",
				CommandTemplate: "docker ps",
				Category:        "Containers",
				Tags:            []string{"bob"},
				AutoExecute:     true,
				ServerScopeIDs:  []string{"srv-b1"},
				IsBuiltIn:       true,
				Version:         9,
				CreatedAtUnixMs: 9000,
				UpdatedAtUnixMs: 9000,
			},
		},
	}, &bobSync)
	if code != http.StatusOK || len(bobSync.Items) != 1 || bobSync.Items[0].Title != "Bob Docker Logs" {
		t.Fatalf("bob sync failed or leaked: code=%d resp=%+v", code, bobSync)
	}

	// Verify exact JSON wire keys via raw GET (readDB) including `serverScopeIds`.
	req, _ := http.NewRequest(http.MethodGet, e.baseURL+"/api/v1/snippets", nil)
	req.Header.Set("Authorization", "Bearer "+aliceTok)
	rawResp, err := e.httpCli.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	rawBody, _ := io.ReadAll(rawResp.Body)
	rawResp.Body.Close()
	if rawResp.StatusCode != http.StatusOK {
		t.Fatalf("GET snippets status %d: %s", rawResp.StatusCode, string(rawBody))
	}
	if !strings.Contains(string(rawBody), `"serverScopeIds":["srv-a1"]`) {
		t.Fatalf("expected camelCase serverScopeIds in wire JSON, got %s", string(rawBody))
	}
	if strings.Contains(string(rawBody), "Bob Docker Logs") {
		t.Fatalf("cross-account snippet leak in Alice GET: %s", string(rawBody))
	}

	// Incremental `?sinceUnixMs=` filters by server_modified_unix_ms so offline/clock-skewed
	// client edits uploaded after a peer's last poll are never skipped (#190 #7b).
	pollCursor := aliceSync.ServerTimeUnixMs
	var emptyDelta SnippetSyncResponse
	if code := e.doJSON(http.MethodGet, fmt.Sprintf("/api/v1/snippets?sinceUnixMs=%d", pollCursor), aliceTok, nil, &emptyDelta); code != http.StatusOK {
		t.Fatalf("empty delta GET status %d", code)
	}
	if len(emptyDelta.Items) != 0 || len(emptyDelta.Tombstones) != 0 {
		t.Fatalf("expected empty delta at pollCursor, got items=%+v tombs=%+v", emptyDelta.Items, emptyDelta.Tombstones)
	}

	laterNow := fixedNow.Add(10 * time.Second)
	e.srv.SetClockForTest(func() time.Time { return laterNow })
	var offlineSync SnippetSyncResponse
	if code := e.doJSON(http.MethodPut, "/api/v1/snippets/sync", aliceTok, SnippetSyncRequest{
		Items: []SnippetSyncItem{{
			ID:              "alice-offline-skew",
			Title:           "Offline Edit",
			CommandTemplate: "echo offline",
			Category:        "Ops",
			Tags:            []string{"a<b>c&d"},
			AutoExecute:     true,
			ServerScopeIDs:  []string{},
			Version:         1,
			CreatedAtUnixMs: 500,
			UpdatedAtUnixMs: 500, // older client timestamp than pollCursor!
		}},
	}, &offlineSync); code != http.StatusOK {
		t.Fatalf("offline skew sync status %d", code)
	}
	var delta SnippetSyncResponse
	if code := e.doJSON(http.MethodGet, fmt.Sprintf("/api/v1/snippets?sinceUnixMs=%d", pollCursor), aliceTok, nil, &delta); code != http.StatusOK {
		t.Fatalf("delta GET status %d", code)
	}
	if len(delta.Items) != 1 || delta.Items[0].ID != "alice-offline-skew" || delta.Items[0].Tags[0] != "a<b>c&d" {
		t.Fatalf("expected alice-offline-skew in server-cursor delta, got %+v", delta.Items)
	}
	// Verify tags_json stored without HTML-escaping (\u003c expansion avoided, #190 #7c).
	var storedRow UserSnippetModel
	if err := e.srv.db.Where("snippet_id = ?", "alice-offline-skew").First(&storedRow).Error; err != nil {
		t.Fatal(err)
	}
	if storedRow.TagsJSON != `["a<b>c&d"]` {
		t.Fatalf("expected unescaped tags_json, got %s", storedRow.TagsJSON)
	}

	// Invalid sinceUnixMs rejected.
	if code := e.doJSON(http.MethodGet, "/api/v1/snippets?sinceUnixMs=-5", aliceTok, nil, nil); code != http.StatusBadRequest {
		t.Fatalf("expected 400 for negative sinceUnixMs, got %d", code)
	}
	if code := e.doJSON(http.MethodGet, "/api/v1/snippets?sinceUnixMs=abc", aliceTok, nil, nil); code != http.StatusBadRequest {
		t.Fatalf("expected 400 for non-numeric sinceUnixMs, got %d", code)
	}
}

func TestSnippetSyncLWWConvergenceAndTombstoneTiebreak(t *testing.T) {
	itemA := SnippetSyncItem{
		ID:              "snp-tie",
		Title:           "Variant A",
		CommandTemplate: "echo alpha",
		Category:        "Ops",
		Tags:            []string{"z", "a"},
		AutoExecute:     true,
		ServerScopeIDs:  []string{"s2", "s1"},
		IsBuiltIn:       false,
		Version:         3,
		CreatedAtUnixMs: 1000,
		UpdatedAtUnixMs: 5000,
	}
	itemB := itemA
	itemB.Title = "Variant B"
	itemB.CommandTemplate = "echo beta"

	// Verify sorted tag/scope invariance of canonical SHA-256 hash.
	itemASwapped := itemA
	itemASwapped.Tags = []string{"a", "z"}
	itemASwapped.ServerScopeIDs = []string{"s1", "s2"}
	if ComputeSnippetCanonicalHash(itemA) != ComputeSnippetCanonicalHash(itemASwapped) {
		t.Fatal("canonical hash must be invariant to tag and scope slice order")
	}

	wantTitle := itemA.Title
	if ComputeSnippetCanonicalHash(itemB) > ComputeSnippetCanonicalHash(itemA) {
		wantTitle = itemB.Title
	}

	// Sync A then B on env1, and B then A on env2 -> must converge to identical winner.
	for _, order := range []struct {
		name  string
		first SnippetSyncItem
		next  SnippetSyncItem
	}{
		{"A_then_B", itemA, itemB},
		{"B_then_A", itemB, itemA},
	} {
		t.Run(order.name, func(t *testing.T) {
			e := newOfflineTestEnv(t, nil)
			tok, _ := registerSnippetTestUser(t, e, "u1", "StrongPass!1234")
			var r1, r2 SnippetSyncResponse
			if code := e.doJSON(http.MethodPut, "/api/v1/snippets/sync", tok, SnippetSyncRequest{Items: []SnippetSyncItem{order.first}}, &r1); code != http.StatusOK {
				t.Fatalf("first sync failed: %d", code)
			}
			if code := e.doJSON(http.MethodPut, "/api/v1/snippets/sync", tok, SnippetSyncRequest{Items: []SnippetSyncItem{order.next}}, &r2); code != http.StatusOK {
				t.Fatalf("second sync failed: %d", code)
			}
			if len(r2.Items) != 1 || r2.Items[0].Title != wantTitle {
				t.Fatalf("order %s diverged: got %+v want title %q", order.name, r2.Items, wantTitle)
			}

			// Higher version at same updatedAtUnixMs wins.
			higherVer := order.first
			higherVer.Title = "Higher Version"
			higherVer.Version = 4
			var r3 SnippetSyncResponse
			if code := e.doJSON(http.MethodPut, "/api/v1/snippets/sync", tok, SnippetSyncRequest{Items: []SnippetSyncItem{higherVer}}, &r3); code != http.StatusOK {
				t.Fatalf("higher version sync failed: %d", code)
			}
			if r3.Items[0].Title != "Higher Version" || r3.Items[0].Version != 4 {
				t.Fatalf("expected higher version win, got %+v", r3.Items[0])
			}

			// Tombstone with EQUAL timestamp (5000 == 5000) beats live item and wipes stored content.
			var r4 SnippetSyncResponse
			if code := e.doJSON(http.MethodPut, "/api/v1/snippets/sync", tok, SnippetSyncRequest{
				Tombstones: []SnippetSyncTombstone{{ID: "snp-tie", Version: 1, DeletedAtUnixMs: 5000}},
			}, &r4); code != http.StatusOK {
				t.Fatalf("tombstone sync failed: %d", code)
			}
			if len(r4.Items) != 0 || len(r4.Tombstones) != 1 || r4.Tombstones[0].DeletedAtUnixMs != 5000 {
				t.Fatalf("expected tombstone win on equal timestamp, got items=%+v tombs=%+v", r4.Items, r4.Tombstones)
			}
			var rawRow UserSnippetModel
			if err := e.srv.db.Where("snippet_id = ?", "snp-tie").First(&rawRow).Error; err != nil {
				t.Fatal(err)
			}
			if rawRow.CommandTemplate != "" || rawRow.Title != "" {
				t.Fatalf("tombstone must clear deleted snippet content on disk: %+v", rawRow)
			}

			// Stale live upload with equal timestamp (even higher version!) MUST NOT resurrect zombie.
			zombie := higherVer
			zombie.Version = 99
			zombie.Title = "Zombie"
			var r5 SnippetSyncResponse
			if code := e.doJSON(http.MethodPut, "/api/v1/snippets/sync", tok, SnippetSyncRequest{Items: []SnippetSyncItem{zombie}}, &r5); code != http.StatusOK {
				t.Fatalf("zombie sync failed: %d", code)
			}
			if len(r5.Items) != 0 || len(r5.Tombstones) != 1 || *r5.ConflictCount != 1 {
				t.Fatalf("zombie resurrected! resp=%+v", r5)
			}

			// Strictly newer live item (5001 > 5000) re-creates snippet cleanly.
			reborn := higherVer
			reborn.UpdatedAtUnixMs = 5001
			reborn.Version = 5
			reborn.Title = "Reborn"
			var r6 SnippetSyncResponse
			if code := e.doJSON(http.MethodPut, "/api/v1/snippets/sync", tok, SnippetSyncRequest{Items: []SnippetSyncItem{reborn}}, &r6); code != http.StatusOK {
				t.Fatalf("reborn sync failed: %d", code)
			}
			if len(r6.Items) != 1 || r6.Items[0].Title != "Reborn" || len(r6.Tombstones) != 0 {
				t.Fatalf("expected reborn snippet, got %+v", r6)
			}
		})
	}
}

func TestSnippetSyncCapsValidationAndDeleteCascade(t *testing.T) {
	e := newOfflineTestEnv(t, nil)
	adminTok, _ := registerSnippetTestUser(t, e, "admin", "StrongPass!1234")
	bobTok, bobID := registerSnippetTestUser(t, e, "bob", "StrongPass!5678")

	// 1. Batch > 500 rejected with 413.
	tooMany := make([]SnippetSyncItem, MaxSnippetSyncBatchSize+1)
	for i := range tooMany {
		tooMany[i] = SnippetSyncItem{
			ID:              fmt.Sprintf("b-%d", i),
			Title:           "t",
			CommandTemplate: "echo 1",
			UpdatedAtUnixMs: 100,
		}
	}
	if code := e.doJSON(http.MethodPut, "/api/v1/snippets/sync", bobTok, SnippetSyncRequest{Items: tooMany}, nil); code != http.StatusRequestEntityTooLarge {
		t.Fatalf("expected 413 for batch > 500, got %d", code)
	}

	// 2. Content > 32 KiB rejected with 400 and zero content echoed back.
	secretNeedle := "SECRET_CMD_PAYLOAD_DO_NOT_ECHO"
	hugeCmd := secretNeedle + strings.Repeat("x", MaxSnippetContentBytes)
	rawReq, _ := json.Marshal(SnippetSyncRequest{
		Items: []SnippetSyncItem{{
			ID:              "huge-1",
			Title:           "huge",
			CommandTemplate: hugeCmd,
			UpdatedAtUnixMs: 100,
		}},
	})
	req, _ := http.NewRequest(http.MethodPut, e.baseURL+"/api/v1/snippets/sync", bytes.NewReader(rawReq))
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("Authorization", "Bearer "+bobTok)
	resp, err := e.httpCli.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	errBody, _ := io.ReadAll(resp.Body)
	resp.Body.Close()
	if resp.StatusCode != http.StatusBadRequest {
		t.Fatalf("expected 400 for >32KiB snippet, got %d", resp.StatusCode)
	}
	if strings.Contains(string(errBody), secretNeedle) {
		t.Fatalf("error response leaked snippet content: %s", string(errBody))
	}

	// 3. Control chars (including C1 0x80..0x9F) in ID and oversized tag (>256B) rejected.
	for _, badID := range []string{"bad\nid", "bad\x00id", "bad id", "", "bad\u0085id", "bad\u009bid"} {
		code := e.doJSON(http.MethodPut, "/api/v1/snippets/sync", bobTok, SnippetSyncRequest{
			Items: []SnippetSyncItem{{ID: badID, Title: "x", CommandTemplate: "ls", UpdatedAtUnixMs: 1}},
		}, nil)
		if code != http.StatusBadRequest {
			t.Fatalf("expected 400 for bad id %q, got %d", badID, code)
		}
	}
	if code := e.doJSON(http.MethodPut, "/api/v1/snippets/sync", bobTok, SnippetSyncRequest{
		Items: []SnippetSyncItem{{
			ID:              "long-tag",
			Title:           "x",
			CommandTemplate: "ls",
			Tags:            []string{strings.Repeat("t", MaxSnippetTagBytes+1)},
			UpdatedAtUnixMs: 1,
		}},
	}, nil); code != http.StatusBadRequest {
		t.Fatalf("expected 400 for tag > %d bytes, got %d", MaxSnippetTagBytes, code)
	}
	// Intra-batch live + tombstone with equal timestamp resolves deterministically to tombstone.
	var intraResp SnippetSyncResponse
	if code := e.doJSON(http.MethodPut, "/api/v1/snippets/sync", bobTok, SnippetSyncRequest{
		Items:      []SnippetSyncItem{{ID: "intra-1", Title: "live", CommandTemplate: "ls", Version: 5, UpdatedAtUnixMs: 100}},
		Tombstones: []SnippetSyncTombstone{{ID: "intra-1", Version: 1, DeletedAtUnixMs: 100}},
	}, &intraResp); code != http.StatusOK {
		t.Fatalf("intra-batch sync failed: %d", code)
	}
	if len(intraResp.Items) != 0 || len(intraResp.Tombstones) != 1 {
		t.Fatalf("expected intra-batch tombstone win on equal timestamp, got %+v", intraResp)
	}
	// Delete intra-1 before exact 2000-row quota test.
	e.srv.db.Where("user_id = ? AND snippet_id = ?", bobID, "intra-1").Delete(&UserSnippetModel{})

	// 4. Total per-user cap (2000): fill 2000 rows in 4 batches of 500 -> OK; 2001st -> 413; update existing -> 200.
	for batch := 0; batch < 4; batch++ {
		items := make([]SnippetSyncItem, 500)
		for i := 0; i < 500; i++ {
			items[i] = SnippetSyncItem{
				ID:              fmt.Sprintf("cap-%04d", batch*500+i),
				Title:           "t",
				CommandTemplate: "ls",
				Version:         1,
				CreatedAtUnixMs: 10,
				UpdatedAtUnixMs: 10,
			}
		}
		if code := e.doJSON(http.MethodPut, "/api/v1/snippets/sync", bobTok, SnippetSyncRequest{Items: items}, nil); code != http.StatusOK {
			t.Fatalf("batch %d expected 200, got %d", batch, code)
		}
	}
	if code := e.doJSON(http.MethodPut, "/api/v1/snippets/sync", bobTok, SnippetSyncRequest{
		Items: []SnippetSyncItem{{ID: "cap-overflow", Title: "t", CommandTemplate: "ls", UpdatedAtUnixMs: 20}},
	}, nil); code != http.StatusRequestEntityTooLarge {
		t.Fatalf("expected 413 when exceeding %d user snippets, got %d", MaxSnippetsPerUser, code)
	}
	if code := e.doJSON(http.MethodPut, "/api/v1/snippets/sync", bobTok, SnippetSyncRequest{
		Items: []SnippetSyncItem{{ID: "cap-0000", Title: "updated", CommandTemplate: "pwd", Version: 2, UpdatedAtUnixMs: 20}},
	}, nil); code != http.StatusOK {
		t.Fatalf("updating existing snippet at quota cap should succeed, got %d", code)
	}

	// Seed 1 snippet for admin so we verify cascade deletes ONLY Bob's rows.
	if code := e.doJSON(http.MethodPut, "/api/v1/snippets/sync", adminTok, SnippetSyncRequest{
		Items: []SnippetSyncItem{{ID: "admin-keep", Title: "keep", CommandTemplate: "uptime", UpdatedAtUnixMs: 50}},
	}, nil); code != http.StatusOK {
		t.Fatalf("admin seed snippet failed: %d", code)
	}

	// 5. Deleting Bob cascades all 2000 of Bob's user_snippets rows while preserving admin's.
	if code := e.doJSON(http.MethodDelete, "/api/v1/admin/users/"+bobID, adminTok, nil, nil); code != http.StatusOK {
		t.Fatalf("admin delete bob failed: %d", code)
	}
	var bobRemaining int64
	if err := e.srv.db.Model(&UserSnippetModel{}).Where("user_id = ?", bobID).Count(&bobRemaining).Error; err != nil {
		t.Fatal(err)
	}
	if bobRemaining != 0 {
		t.Fatalf("expected 0 remaining snippets for deleted user bob, got %d", bobRemaining)
	}
	var adminList SnippetSyncResponse
	if code := e.doJSON(http.MethodGet, "/api/v1/snippets", adminTok, nil, &adminList); code != http.StatusOK || len(adminList.Items) != 1 {
		t.Fatalf("expected admin snippet preserved, code=%d resp=%+v", code, adminList)
	}
}
