package server

import (
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"
	"unicode/utf8"

	"github.com/golang-jwt/jwt/v5"
	"github.com/gorilla/websocket"

	"sshmon/mesh/proto"
)

type roundTripFunc func(*http.Request) (*http.Response, error)

func (f roundTripFunc) RoundTrip(r *http.Request) (*http.Response, error) {
	return f(r)
}

// newOfflineTestEnv spins up a Server backed by SQLite + in-memory net.Pipe HTTP/WS transport
// with STUN and UDP relay disabled so tests perform zero loopback TCP or UDP binds.
func newOfflineTestEnv(t *testing.T, mutateCfg func(*Config)) *testEnv {
	t.Helper()
	dbPath := filepath.Join(t.TempDir(), "airtty_inbox_test.db")
	cfg := DefaultConfig()
	cfg.DBDriver = "sqlite"
	cfg.DBDSN = dbPath
	cfg.STUNPort1 = -1
	cfg.STUNPort2 = -1
	cfg.UDPRelayPort = -1
	cfg.PublicServerURL = "https://mesh.example.com"
	if mutateCfg != nil {
		mutateCfg(&cfg)
	}

	srv, err := New(cfg)
	if err != nil {
		t.Fatalf("server.New failed: %v", err)
	}

	ln := newPipeListener()
	httpSrv := &http.Server{Handler: srv.Handler()}
	go func() {
		_ = httpSrv.Serve(ln)
	}()

	httpCli := &http.Client{
		Transport: &http.Transport{
			DialContext: ln.DialContext,
		},
		Timeout: 10 * time.Second,
	}
	wsDialer := &websocket.Dialer{
		NetDialContext:   ln.DialContext,
		HandshakeTimeout: 5 * time.Second,
	}

	t.Cleanup(func() {
		_ = httpSrv.Close()
		_ = ln.Close()
		_ = srv.Close()
	})

	return &testEnv{
		t:        t,
		dbPath:   dbPath,
		srv:      srv,
		httpSrv:  httpSrv,
		httpCli:  httpCli,
		wsDialer: wsDialer,
		baseURL:  "http://airtty.local",
		wsBase:   "ws://airtty.local",
	}
}

func registerSignedTestNode(t *testing.T, e *testEnv, accessToken, name string) (proto.NodeInfo, ed25519.PublicKey, ed25519.PrivateKey) {
	t.Helper()
	pub, priv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatalf("generate node ed25519 key: %v", err)
	}
	req := proto.RegisterNodeRequest{
		Name:      name,
		Hostname:  name + ".local",
		OSType:    "darwin",
		Version:   "1.0.0",
		PublicKey: base64.StdEncoding.EncodeToString(pub),
	}
	var out proto.NodeInfo
	if code := e.doJSON(http.MethodPost, "/api/v1/nodes/register", accessToken, req, &out); code != http.StatusOK {
		t.Fatalf("register node %s failed: HTTP %d", name, code)
	}
	return out, pub, priv
}

func TestSQLiteReadPoolSplitAndQueryOnlyEnforcement(t *testing.T) {
	// Include a space in the directory name to verify file: URI encoding works cleanly.
	spacedDir := filepath.Join(t.TempDir(), "airtty data dir")
	fileDSN := filepath.Join(spacedDir, "airtty.db")

	writeDB, readDB, err := OpenDBPools("sqlite", fileDSN)
	if err != nil {
		t.Fatalf("OpenDBPools(file) failed: %v", err)
	}
	defer func() {
		closeGormDB(readDB)
		closeGormDB(writeDB)
	}()

	if writeDB == readDB {
		t.Fatal("expected separate readDB pool for SQLite file DSN, got shared pointer")
	}
	wSQL, err := writeDB.DB()
	if err != nil {
		t.Fatal(err)
	}
	rSQL, err := readDB.DB()
	if err != nil {
		t.Fatal(err)
	}
	if wSQL == rSQL {
		t.Fatal("expected distinct *sql.DB instances for writer and reader pools")
	}
	if got := wSQL.Stats().MaxOpenConnections; got != 1 {
		t.Fatalf("expected writer MaxOpenConnections=1, got %d", got)
	}
	if got := rSQL.Stats().MaxOpenConnections; got != 4 {
		t.Fatalf("expected reader MaxOpenConnections=4, got %d", got)
	}

	// Verify write via writeDB is visible via readDB.
	now := time.Now().UTC()
	ws := WorkspaceModel{
		ID:             "ws-pool-1",
		UserID:         "user-1",
		NodeID:         "node-1",
		ProjectName:    "airtty",
		TitleRedacted:  "pool test",
		Branch:         "main",
		LifecycleState: WorkspaceLifecycleActive,
		UpdatedAt:      now,
	}
	if err := writeDB.Create(&ws).Error; err != nil {
		t.Fatalf("writeDB insert failed: %v", err)
	}

	// Open 4 concurrent queries against readDB and verify every connection enforces query_only=ON.
	ctx := context.Background()
	conns := make([]interface{ Close() error }, 0, 4)
	for i := 0; i < 4; i++ {
		c, cerr := rSQL.Conn(ctx)
		if cerr != nil {
			t.Fatalf("acquire read conn %d: %v", i, cerr)
		}
		conns = append(conns, c)
		var qOnly int
		if err := c.QueryRowContext(ctx, "PRAGMA query_only;").Scan(&qOnly); err != nil {
			t.Fatalf("conn %d pragma query_only: %v", i, err)
		}
		if qOnly != 1 {
			t.Fatalf("conn %d expected PRAGMA query_only=1, got %d", i, qOnly)
		}
		if _, werr := c.ExecContext(ctx, "DELETE FROM workspaces WHERE id = 'ws-pool-1';"); werr == nil {
			t.Fatalf("conn %d expected write failure on read-only pool, got nil", i)
		}
	}
	for _, c := range conns {
		_ = c.Close()
	}

	var fetched WorkspaceModel
	if err := readDB.First(&fetched, "id = ?", "ws-pool-1").Error; err != nil {
		t.Fatalf("readDB query failed: %v", err)
	}
	if fetched.TitleRedacted != "pool test" {
		t.Fatalf("unexpected fetched workspace: %+v", fetched)
	}

	// Verify in-memory DSNs reuse the primary db handle instead of opening a separate pool.
	for _, memDSN := range []string{":memory:", "file:airtty_mem_pool?mode=memory&cache=shared"} {
		mw, mr, merr := OpenDBPools("sqlite", memDSN)
		if merr != nil {
			t.Fatalf("OpenDBPools(%q) failed: %v", memDSN, merr)
		}
		if mw != mr {
			t.Fatalf("OpenDBPools(%q): expected readDB to reuse writeDB", memDSN)
		}
		closeGormDB(mw)
	}

	// Verify Server.Shutdown closes both file pools cleanly.
	e := newOfflineTestEnv(t, nil)
	if e.srv.readDB == nil || e.srv.readDB == e.srv.db {
		t.Fatal("expected Server to open dedicated readDB pool for file SQLite")
	}
	if err := e.srv.Close(); err != nil {
		t.Fatalf("Server.Close failed: %v", err)
	}
	// Idempotent second close must not panic.
	if err := e.srv.Close(); err != nil {
		t.Fatalf("second Server.Close failed: %v", err)
	}
}

func TestInboxWorkspaceSyncRedactionAndCrossAccountIsolation(t *testing.T) {
	e := newOfflineTestEnv(t, nil)
	alice := registerTestUser(t, e, "alice_ws", "StrongPass123!")
	bob := registerTestUser(t, e, "bob_ws", "StrongPass123!")
	aliceNode, _, _ := registerSignedTestNode(t, e, alice.AccessToken, "alice-mac")

	// Unauthenticated request rejected.
	if code := e.doJSON(http.MethodPost, "/api/v1/workspaces/sync", "", WorkspaceSyncRequest{
		ID:     "ws-1",
		NodeID: aliceNode.ID,
	}, nil); code != http.StatusUnauthorized {
		t.Fatalf("expected 401 unauthenticated, got %d", code)
	}

	// Invalid lifecycle rejected.
	if code := e.doJSON(http.MethodPost, "/api/v1/workspaces/sync", alice.AccessToken, WorkspaceSyncRequest{
		ID:             "ws-1",
		NodeID:         aliceNode.ID,
		LifecycleState: "bogus_state",
	}, nil); code != http.StatusBadRequest {
		t.Fatalf("expected 400 invalid lifecycleState, got %d", code)
	}

	// Upsert with embedded secrets gets strictly redacted before persistence.
	var synced WorkspaceInfo
	rawSecret := "sk-proj-abcDEF1234567890xyz"
	if code := e.doJSON(http.MethodPost, "/api/v1/workspaces/sync", alice.AccessToken, WorkspaceSyncRequest{
		ID:             "ws-1",
		NodeID:         aliceNode.ID,
		ProjectName:    "repo https://admin:s3cr3t@git.example.com/org/app",
		TitleRedacted:  "Fix auth token=" + rawSecret + " Bearer supersecrettoken1234",
		Branch:         "feat/inbox",
		LifecycleState: WorkspaceLifecycleActive,
	}, &synced); code != http.StatusOK {
		t.Fatalf("workspace sync failed: HTTP %d", code)
	}
	if strings.Contains(synced.TitleRedacted, rawSecret) ||
		strings.Contains(synced.TitleRedacted, "supersecrettoken1234") ||
		strings.Contains(synced.ProjectName, "s3cr3t") {
		t.Fatalf("raw secret leaked into synced workspace: %+v", synced)
	}

	// Update existing workspace.
	if code := e.doJSON(http.MethodPost, "/api/v1/workspaces/sync", alice.AccessToken, WorkspaceSyncRequest{
		ID:             "ws-1",
		NodeID:         aliceNode.ID,
		ProjectName:    "airtty",
		TitleRedacted:  "Auth refactor ready",
		Branch:         "feat/inbox",
		LifecycleState: WorkspaceLifecycleInReview,
	}, &synced); code != http.StatusOK {
		t.Fatalf("workspace update failed: HTTP %d", code)
	}
	if synced.LifecycleState != WorkspaceLifecycleInReview {
		t.Fatalf("expected lifecycle in_review, got %s", synced.LifecycleState)
	}

	// Cross-account overwrite of Alice's workspace returns 403.
	if code := e.doJSON(http.MethodPost, "/api/v1/workspaces/sync", bob.AccessToken, WorkspaceSyncRequest{
		ID:     "ws-1",
		NodeID: "bob-local",
	}, nil); code != http.StatusForbidden {
		t.Fatalf("expected 403 cross-account workspace overwrite, got %d", code)
	}

	// Cross-account binding to Alice's node returns 403.
	if code := e.doJSON(http.MethodPost, "/api/v1/workspaces/sync", bob.AccessToken, WorkspaceSyncRequest{
		ID:     "ws-bob-1",
		NodeID: aliceNode.ID,
	}, nil); code != http.StatusForbidden {
		t.Fatalf("expected 403 cross-account node reference, got %d", code)
	}

	// Bob lists workspaces and sees zero of Alice's.
	var bobList struct {
		Workspaces []WorkspaceInfo `json:"workspaces"`
	}
	if code := e.doJSON(http.MethodGet, "/api/v1/workspaces", bob.AccessToken, nil, &bobList); code != http.StatusOK {
		t.Fatalf("GET /api/v1/workspaces failed: HTTP %d", code)
	}
	if len(bobList.Workspaces) != 0 {
		t.Fatalf("expected 0 workspaces for bob, got %d", len(bobList.Workspaces))
	}
}

func TestInboxEventIngestCanonicalValidationDedupAndRedaction(t *testing.T) {
	baseNow := time.Date(2026, 12, 7, 12, 0, 0, 0, time.UTC)
	curNow := baseNow
	var clockMu sync.Mutex

	e := newOfflineTestEnv(t, nil)
	e.srv.SetClockForTest(func() time.Time {
		clockMu.Lock()
		defer clockMu.Unlock()
		return curNow
	})

	alice := registerTestUser(t, e, "alice_ev", "StrongPass123!")
	bob := registerTestUser(t, e, "bob_ev", "StrongPass123!")
	aliceNode, _, _ := registerSignedTestNode(t, e, alice.AccessToken, "alice-dev")

	nowMs := baseNow.UnixMilli()

	// Reject non-canonical vendor event kind.
	if code := e.doJSON(http.MethodPost, "/api/v1/events/ingest", alice.AccessToken, EventIngestRequest{
		EventID:          "ev-bad-1",
		SessionID:        "sess-1",
		NodeID:           aliceNode.ID,
		Seq:              1,
		Kind:             proto.AgentEventKind("permission.asked"),
		AgentKind:        proto.AgentKindOpenCode,
		Source:           proto.IntegrationAdapterL1,
		TurnState:        proto.TurnStateWaitingApproval,
		OccurredAtUnixMs: nowMs,
	}, nil); code != http.StatusBadRequest {
		t.Fatalf("expected 400 for vendor event kind, got %d", code)
	}

	// Ingest non-approval canonical events with secrets in summary.
	var evResp struct {
		OK             bool             `json:"ok"`
		Deduplicated   bool             `json:"deduplicated"`
		Event          SessionEventInfo `json:"event"`
		Approval       *ApprovalInfo    `json:"approval"`
		OutboxCategory string           `json:"outboxCategory"`
	}
	secretGH := "ghp_1234567890abcdefABCDEF"
	if code := e.doJSON(http.MethodPost, "/api/v1/events/ingest", alice.AccessToken, EventIngestRequest{
		EventID:          "ev-start-1",
		SessionID:        "sess-1",
		WorkspaceID:      "ws-a",
		NodeID:           aliceNode.ID,
		Seq:              1,
		Kind:             proto.EventSessionStarted,
		AgentKind:        proto.AgentKindClaude,
		Source:           proto.IntegrationAdapterL1,
		TurnState:        proto.TurnStateIdle,
		SummaryRedacted:  "Started with GITHUB_TOKEN=" + secretGH,
		OccurredAtUnixMs: nowMs,
	}, &evResp); code != http.StatusOK || evResp.Deduplicated {
		t.Fatalf("expected fresh ingest 200, got code=%d resp=%+v", code, evResp)
	}
	if strings.Contains(evResp.Event.SummaryRedacted, secretGH) {
		t.Fatalf("summary secret was not redacted: %s", evResp.Event.SummaryRedacted)
	}

	// Duplicate event_id is idempotent.
	if code := e.doJSON(http.MethodPost, "/api/v1/events/ingest", alice.AccessToken, EventIngestRequest{
		EventID:          "ev-start-1",
		SessionID:        "sess-1",
		NodeID:           aliceNode.ID,
		Seq:              99,
		Kind:             proto.EventSessionStarted,
		AgentKind:        proto.AgentKindClaude,
		Source:           proto.IntegrationAdapterL1,
		TurnState:        proto.TurnStateIdle,
		OccurredAtUnixMs: nowMs,
	}, &evResp); code != http.StatusOK || !evResp.Deduplicated {
		t.Fatalf("expected deduplicated=true on duplicate event_id, got code=%d resp=%+v", code, evResp)
	}

	// Duplicate (user_id, session_id, seq) with new event_id is also idempotent.
	if code := e.doJSON(http.MethodPost, "/api/v1/events/ingest", alice.AccessToken, EventIngestRequest{
		EventID:          "ev-start-1-retry",
		SessionID:        "sess-1",
		NodeID:           aliceNode.ID,
		Seq:              1,
		Kind:             proto.EventTurnWorking,
		AgentKind:        proto.AgentKindClaude,
		Source:           proto.IntegrationAdapterL1,
		TurnState:        proto.TurnStateThinking,
		OccurredAtUnixMs: nowMs + 100,
	}, &evResp); code != http.StatusOK || !evResp.Deduplicated {
		t.Fatalf("expected deduplicated=true on duplicate (user,session,seq), got code=%d resp=%+v", code, evResp)
	}

	// Cross-account colliding event_id returns 403 without leaking Alice's event.
	if code := e.doJSON(http.MethodPost, "/api/v1/events/ingest", bob.AccessToken, EventIngestRequest{
		EventID:          "ev-start-1",
		SessionID:        "sess-bob",
		Seq:              1,
		Kind:             proto.EventSessionStarted,
		AgentKind:        proto.AgentKindCodex,
		Source:           proto.IntegrationAdapterL1,
		TurnState:        proto.TurnStateIdle,
		OccurredAtUnixMs: nowMs,
	}, nil); code != http.StatusForbidden {
		t.Fatalf("expected 403 on cross-account duplicate event_id, got %d", code)
	}

	// Bob CAN ingest same (session_id, seq) with a distinct event_id (scoped per user_id).
	if code := e.doJSON(http.MethodPost, "/api/v1/events/ingest", bob.AccessToken, EventIngestRequest{
		EventID:          "ev-bob-1",
		SessionID:        "sess-1",
		Seq:              1,
		Kind:             proto.EventTurnCompleted,
		AgentKind:        proto.AgentKindGemini,
		Source:           proto.IntegrationAdapterL2,
		TurnState:        proto.TurnStateTurnDone,
		SummaryRedacted:  "bob done",
		OccurredAtUnixMs: nowMs,
	}, nil); code != http.StatusOK {
		t.Fatalf("expected bob same (session,seq) to succeed, got %d", code)
	}

	// Ingest low-risk approval.requested -> AI_APPROVAL + secret redaction + outbox row.
	rawAPIKey := "sk-live-secretkey1234567890"
	var aprLowResp struct {
		OK             bool          `json:"ok"`
		Deduplicated   bool          `json:"deduplicated"`
		Approval       *ApprovalInfo `json:"approval"`
		OutboxCategory string        `json:"outboxCategory"`
	}
	if code := e.doJSON(http.MethodPost, "/api/v1/events/ingest", alice.AccessToken, EventIngestRequest{
		EventID:          "ev-apr-low",
		SessionID:        "sess-1",
		WorkspaceID:      "ws-a",
		NodeID:           aliceNode.ID,
		Seq:              2,
		Kind:             proto.EventApprovalRequested,
		AgentKind:        proto.AgentKindClaude,
		Source:           proto.IntegrationAdapterL1,
		TurnState:        proto.TurnStateWaitingApproval,
		OccurredAtUnixMs: nowMs + 1000,
		Approval: &ApprovalIngestPayload{
			ApprovalEnvelope: proto.ApprovalEnvelope{
				ApprovalID:             "apr-low-1",
				SessionID:              "sess-1",
				WorkspaceID:            "ws-a",
				NodeID:                 aliceNode.ID,
				AgentKind:              proto.AgentKindClaude,
				ToolName:               "shell",
				CommandPreviewRedacted: "curl -H 'Authorization: Bearer mytoken999999' -e API_KEY=" + rawAPIKey,
				RiskLevel:              proto.RiskMedium,
				PolicyTier:             proto.PolicyTierBAsk,
				Status:                 proto.ApprovalPending,
				CreatedAtUnixMs:        nowMs + 1000,
				ExpiresAtUnixMs:        nowMs + 60_000,
			},
		},
	}, &aprLowResp); code != http.StatusOK {
		t.Fatalf("ingest low approval failed: HTTP %d", code)
	}
	if aprLowResp.OutboxCategory != APNsCategoryApproval {
		t.Fatalf("expected category %s, got %s", APNsCategoryApproval, aprLowResp.OutboxCategory)
	}
	if aprLowResp.Approval == nil || aprLowResp.Approval.Nonce == "" {
		t.Fatalf("expected generated nonce on approval, got %+v", aprLowResp.Approval)
	}
	if strings.Contains(aprLowResp.Approval.CommandPreviewRedacted, rawAPIKey) ||
		strings.Contains(aprLowResp.Approval.CommandPreviewRedacted, "mytoken999999") {
		t.Fatalf("raw secret leaked in stored approval preview: %s", aprLowResp.Approval.CommandPreviewRedacted)
	}

	// Ingest low-risk + tier_c_escalate -> MUST choose AI_APPROVAL_HIGH_RISK!
	var aprTierCResp struct {
		OutboxCategory string `json:"outboxCategory"`
	}
	if code := e.doJSON(http.MethodPost, "/api/v1/events/ingest", alice.AccessToken, EventIngestRequest{
		EventID:          "ev-apr-tierc",
		SessionID:        "sess-1",
		NodeID:           aliceNode.ID,
		Seq:              3,
		Kind:             proto.EventApprovalRequested,
		AgentKind:        proto.AgentKindAgy,
		Source:           proto.IntegrationAdapterL1,
		TurnState:        proto.TurnStateWaitingApproval,
		OccurredAtUnixMs: nowMs + 2000,
		Approval: &ApprovalIngestPayload{
			ApprovalEnvelope: proto.ApprovalEnvelope{
				ApprovalID:             "apr-tierc-1",
				SessionID:              "sess-1",
				NodeID:                 aliceNode.ID,
				AgentKind:              proto.AgentKindAgy,
				ToolName:               "git",
				CommandPreviewRedacted: "git push origin main",
				RiskLevel:              proto.RiskLow,
				PolicyTier:             proto.PolicyTierCEscalate,
				Status:                 proto.ApprovalPending,
				CreatedAtUnixMs:        nowMs + 2000,
				ExpiresAtUnixMs:        nowMs + 300_000,
			},
			Nonce: "nonce-tierc-fixed",
		},
	}, &aprTierCResp); code != http.StatusOK {
		t.Fatalf("ingest tier_c approval failed: HTTP %d", code)
	}
	if aprTierCResp.OutboxCategory != APNsCategoryApprovalHighRisk {
		t.Fatalf("expected %s for tier_c_escalate, got %s", APNsCategoryApprovalHighRisk, aprTierCResp.OutboxCategory)
	}

	// Ingest high-risk + tier_b_ask -> MUST also choose AI_APPROVAL_HIGH_RISK!
	var aprHighResp struct {
		OutboxCategory string `json:"outboxCategory"`
	}
	if code := e.doJSON(http.MethodPost, "/api/v1/events/ingest", alice.AccessToken, EventIngestRequest{
		EventID:          "ev-apr-high",
		SessionID:        "sess-1",
		NodeID:           aliceNode.ID,
		Seq:              4,
		Kind:             proto.EventApprovalRequested,
		AgentKind:        proto.AgentKindClaude,
		Source:           proto.IntegrationAdapterL1,
		TurnState:        proto.TurnStateWaitingApproval,
		OccurredAtUnixMs: nowMs + 2500,
		Approval: &ApprovalIngestPayload{
			ApprovalEnvelope: proto.ApprovalEnvelope{
				ApprovalID:             "apr-high-1",
				SessionID:              "sess-1",
				NodeID:                 aliceNode.ID,
				AgentKind:              proto.AgentKindClaude,
				ToolName:               "shell",
				CommandPreviewRedacted: "rm -rf /var/tmp/build",
				RiskLevel:              proto.RiskHigh,
				PolicyTier:             proto.PolicyTierBAsk,
				Status:                 proto.ApprovalPending,
				CreatedAtUnixMs:        nowMs + 2500,
				ExpiresAtUnixMs:        nowMs + 300_000,
			},
		},
	}, &aprHighResp); code != http.StatusOK {
		t.Fatalf("ingest high approval failed: HTTP %d", code)
	}
	if aprHighResp.OutboxCategory != APNsCategoryApprovalHighRisk {
		t.Fatalf("expected %s for high risk, got %s", APNsCategoryApprovalHighRisk, aprHighResp.OutboxCategory)
	}

	// Re-ingesting duplicate approval.requested MUST NOT enqueue duplicate outbox rows.
	if code := e.doJSON(http.MethodPost, "/api/v1/events/ingest", alice.AccessToken, EventIngestRequest{
		EventID:          "ev-apr-tierc",
		SessionID:        "sess-1",
		NodeID:           aliceNode.ID,
		Seq:              3,
		Kind:             proto.EventApprovalRequested,
		AgentKind:        proto.AgentKindAgy,
		Source:           proto.IntegrationAdapterL1,
		TurnState:        proto.TurnStateWaitingApproval,
		OccurredAtUnixMs: nowMs + 2000,
		Approval: &ApprovalIngestPayload{
			ApprovalEnvelope: proto.ApprovalEnvelope{
				ApprovalID:      "apr-tierc-1",
				SessionID:       "sess-1",
				AgentKind:       proto.AgentKindAgy,
				ToolName:        "git",
				RiskLevel:       proto.RiskLow,
				PolicyTier:      proto.PolicyTierCEscalate,
				Status:          proto.ApprovalPending,
				CreatedAtUnixMs: nowMs + 2000,
				ExpiresAtUnixMs: nowMs + 300_000,
			},
		},
	}, nil); code != http.StatusOK {
		t.Fatalf("dedup approval ingest failed: HTTP %d", code)
	}

	var outboxCount int64
	e.srv.db.Model(&NotificationOutboxModel{}).Where("approval_id = ?", "apr-tierc-1").Count(&outboxCount)
	if outboxCount != 1 {
		t.Fatalf("expected exactly 1 outbox row for apr-tierc-1, got %d", outboxCount)
	}

	// Verify remaining canonical kinds (approval.resolved, turn.failed) pass validation.
	if code := e.doJSON(http.MethodPost, "/api/v1/events/ingest", alice.AccessToken, EventIngestRequest{
		EventID:          "ev-resolved-1",
		SessionID:        "sess-1",
		Seq:              5,
		Kind:             proto.EventApprovalResolved,
		AgentKind:        proto.AgentKindClaude,
		Source:           proto.IntegrationAdapterL1,
		TurnState:        proto.TurnStateToolRunning,
		OccurredAtUnixMs: nowMs + 3000,
		Approval: &ApprovalIngestPayload{
			ApprovalEnvelope: proto.ApprovalEnvelope{
				ApprovalID:      "apr-auto-9",
				SessionID:       "sess-1",
				AgentKind:       proto.AgentKindClaude,
				ToolName:        "read",
				RiskLevel:       proto.RiskLow,
				PolicyTier:      proto.PolicyTierAAuto,
				Status:          proto.ApprovalAutoApproved,
				DecisionSource:  proto.DecisionAutoPolicy,
				CreatedAtUnixMs: nowMs + 2900,
				ExpiresAtUnixMs: nowMs + 300_000,
			},
		},
	}, nil); code != http.StatusOK {
		t.Fatalf("ingest approval.resolved failed: HTTP %d", code)
	}
	if code := e.doJSON(http.MethodPost, "/api/v1/events/ingest", alice.AccessToken, EventIngestRequest{
		EventID:          "ev-failed-1",
		SessionID:        "sess-1",
		Seq:              6,
		Kind:             proto.EventTurnFailed,
		AgentKind:        proto.AgentKindClaude,
		Source:           proto.IntegrationProbeL3,
		TurnState:        proto.TurnStateError,
		SummaryRedacted:  "test failed with exit 1",
		OccurredAtUnixMs: nowMs + 4000,
	}, nil); code != http.StatusOK {
		t.Fatalf("ingest turn.failed failed: HTTP %d", code)
	}

	// Advance clock by 2 minutes so apr-low-1 (60s TTL) expires, while tierc/high (300s TTL) stay active.
	clockMu.Lock()
	curNow = baseNow.Add(2 * time.Minute)
	clockMu.Unlock()

	var inboxResp struct {
		Approvals    []ApprovalInfo     `json:"approvals"`
		Events       []SessionEventInfo `json:"events"`
		ExpiredCount int64              `json:"expiredCount"`
	}
	if code := e.doJSON(http.MethodGet, "/api/v1/inbox/pending", alice.AccessToken, nil, &inboxResp); code != http.StatusOK {
		t.Fatalf("GET /api/v1/inbox/pending failed: HTTP %d", code)
	}
	if inboxResp.ExpiredCount != 1 {
		t.Fatalf("expected expiredCount=1, got %d", inboxResp.ExpiredCount)
	}
	if len(inboxResp.Approvals) != 2 {
		t.Fatalf("expected 2 active approvals, got %d", len(inboxResp.Approvals))
	}
	var expiredRow ApprovalModel
	if err := e.srv.db.First(&expiredRow, "id = ?", "apr-low-1").Error; err != nil {
		t.Fatal(err)
	}
	if expiredRow.Status != string(proto.ApprovalExpired) || expiredRow.DecisionSource != string(proto.DecisionTimeoutDeny) {
		t.Fatalf("expected apr-low-1 marked expired/timeout_deny, got status=%s source=%s", expiredRow.Status, expiredRow.DecisionSource)
	}

	// Bob's inbox must NOT contain Alice's approvals or events.
	var bobInbox struct {
		Approvals []ApprovalInfo     `json:"approvals"`
		Events    []SessionEventInfo `json:"events"`
	}
	if code := e.doJSON(http.MethodGet, "/api/v1/inbox/pending", bob.AccessToken, nil, &bobInbox); code != http.StatusOK {
		t.Fatalf("bob GET /api/v1/inbox/pending failed: HTTP %d", code)
	}
	if len(bobInbox.Approvals) != 0 || len(bobInbox.Events) != 1 || bobInbox.Events[0].EventID != "ev-bob-1" {
		t.Fatalf("cross-account isolation broken for bob inbox: %+v", bobInbox)
	}
}

func TestApprovalDecideEd25519VerificationCASAndScopeDowngrade(t *testing.T) {
	baseNow := time.Date(2026, 12, 7, 13, 0, 0, 0, time.UTC)
	curNow := baseNow
	var clockMu sync.Mutex

	e := newOfflineTestEnv(t, nil)
	e.srv.SetClockForTest(func() time.Time {
		clockMu.Lock()
		defer clockMu.Unlock()
		return curNow
	})

	alice := registerTestUser(t, e, "alice_dec", "StrongPass123!")
	bob := registerTestUser(t, e, "bob_dec", "StrongPass123!")

	targetNode, _, _ := registerSignedTestNode(t, e, alice.AccessToken, "alice-linux")
	phoneNode, _, phonePriv := registerSignedTestNode(t, e, alice.AccessToken, "alice-iphone")
	pendingNode, _, pendingPriv := registerSignedTestNode(t, e, alice.AccessToken, "alice-pending")
	revokedNode, _, revokedPriv := registerSignedTestNode(t, e, alice.AccessToken, "alice-revoked")
	bobNode, _, bobPriv := registerSignedTestNode(t, e, bob.AccessToken, "bob-iphone")

	// Mark pendingNode as awaiting approval and delete revokedNode.
	e.srv.db.Model(&NodeModel{}).Where("id = ?", pendingNode.ID).Update("pending_approval", true)
	if code := e.doJSON(http.MethodDelete, "/api/v1/nodes/"+revokedNode.ID, alice.AccessToken, nil, nil); code != http.StatusOK {
		t.Fatalf("delete revokedNode failed: %d", code)
	}

	nowMs := baseNow.UnixMilli()
	createApproval := func(id, nonce string, seq int64, tier proto.PolicyTier, risk proto.RiskLevel, ttl time.Duration) {
		t.Helper()
		if code := e.doJSON(http.MethodPost, "/api/v1/events/ingest", alice.AccessToken, EventIngestRequest{
			EventID:          "ev-" + id,
			SessionID:        "sess-dec",
			WorkspaceID:      "ws-dec",
			NodeID:           targetNode.ID,
			Seq:              seq,
			Kind:             proto.EventApprovalRequested,
			AgentKind:        proto.AgentKindClaude,
			Source:           proto.IntegrationAdapterL1,
			TurnState:        proto.TurnStateWaitingApproval,
			OccurredAtUnixMs: nowMs,
			Approval: &ApprovalIngestPayload{
				ApprovalEnvelope: proto.ApprovalEnvelope{
					ApprovalID:             id,
					SessionID:              "sess-dec",
					WorkspaceID:            "ws-dec",
					NodeID:                 targetNode.ID,
					AgentKind:              proto.AgentKindClaude,
					ToolName:               "git",
					CommandPreviewRedacted: "git push --force origin feat",
					RiskLevel:              risk,
					PolicyTier:             tier,
					Status:                 proto.ApprovalPending,
					CreatedAtUnixMs:        nowMs,
					ExpiresAtUnixMs:        baseNow.Add(ttl).UnixMilli(),
				},
				Nonce: nonce,
			},
		}, nil); code != http.StatusOK {
			t.Fatalf("ingest approval %s failed: HTTP %d", id, code)
		}
	}

	createApproval("apr-c1", "nonce-c1", 1, proto.PolicyTierCEscalate, proto.RiskCritical, 5*time.Minute)

	// Verify canonical signing format matches byte-for-byte specification.
	wantMsg := "airtty-approval-v1:\napr-c1\ntrue\nworkspace\nnonce-c1\n" + fmt.Sprintf("%d", nowMs)
	if got := ApprovalDecisionSigningMessage("apr-c1", true, proto.ApprovalScopeWorkspace, "nonce-c1", nowMs); got != wantMsg {
		t.Fatalf("canonical signing message mismatch:\ngot:  %q\nwant: %q", got, wantMsg)
	}

	validSig, err := SignApprovalDecision(phonePriv, "apr-c1", true, proto.ApprovalScopeWorkspace, "nonce-c1", nowMs)
	if err != nil {
		t.Fatal(err)
	}

	// 1. Unauthenticated -> 401
	if code := e.doJSON(http.MethodPost, "/api/v1/approvals/apr-c1/decide", "", ApprovalDecideRequest{
		Allow: true, Scope: proto.ApprovalScopeWorkspace, ActorDeviceID: phoneNode.ID, Signature: validSig, DecidedAtUnixMs: nowMs,
	}, nil); code != http.StatusUnauthorized {
		t.Fatalf("expected 401 unauthenticated, got %d", code)
	}

	// 2. Cross-account caller -> 403
	bobSig, _ := SignApprovalDecision(bobPriv, "apr-c1", true, proto.ApprovalScopeOnce, "nonce-c1", nowMs)
	if code := e.doJSON(http.MethodPost, "/api/v1/approvals/apr-c1/decide", bob.AccessToken, ApprovalDecideRequest{
		Allow: true, Scope: proto.ApprovalScopeOnce, ActorDeviceID: bobNode.ID, Signature: bobSig, DecidedAtUnixMs: nowMs,
	}, nil); code != http.StatusForbidden {
		t.Fatalf("expected 403 cross-account caller, got %d", code)
	}

	// 3. Alice passing Bob's actorDeviceId -> 403
	if code := e.doJSON(http.MethodPost, "/api/v1/approvals/apr-c1/decide", alice.AccessToken, ApprovalDecideRequest{
		Allow: true, Scope: proto.ApprovalScopeOnce, ActorDeviceID: bobNode.ID, Signature: bobSig, DecidedAtUnixMs: nowMs,
	}, nil); code != http.StatusForbidden {
		t.Fatalf("expected 403 cross-account actor device, got %d", code)
	}

	// 4. Pending (unapproved) same-account device -> 403
	pendingSig, _ := SignApprovalDecision(pendingPriv, "apr-c1", true, proto.ApprovalScopeOnce, "nonce-c1", nowMs)
	if code := e.doJSON(http.MethodPost, "/api/v1/approvals/apr-c1/decide", alice.AccessToken, ApprovalDecideRequest{
		Allow: true, Scope: proto.ApprovalScopeOnce, ActorDeviceID: pendingNode.ID, Signature: pendingSig, DecidedAtUnixMs: nowMs,
	}, nil); code != http.StatusForbidden {
		t.Fatalf("expected 403 pending actor device, got %d", code)
	}

	// 5. Revoked (deleted) device -> 403
	revokedSig, _ := SignApprovalDecision(revokedPriv, "apr-c1", true, proto.ApprovalScopeOnce, "nonce-c1", nowMs)
	if code := e.doJSON(http.MethodPost, "/api/v1/approvals/apr-c1/decide", alice.AccessToken, ApprovalDecideRequest{
		Allow: true, Scope: proto.ApprovalScopeOnce, ActorDeviceID: revokedNode.ID, Signature: revokedSig, DecidedAtUnixMs: nowMs,
	}, nil); code != http.StatusForbidden {
		t.Fatalf("expected 403 revoked actor device, got %d", code)
	}

	// 6. Forged signature (wrong key / tampered allow / tampered nonce) -> 401
	_, attackerPriv, _ := ed25519.GenerateKey(rand.Reader)
	forgedSig, _ := SignApprovalDecision(attackerPriv, "apr-c1", true, proto.ApprovalScopeWorkspace, "nonce-c1", nowMs)
	if code := e.doJSON(http.MethodPost, "/api/v1/approvals/apr-c1/decide", alice.AccessToken, ApprovalDecideRequest{
		Allow: true, Scope: proto.ApprovalScopeWorkspace, ActorDeviceID: phoneNode.ID, Signature: forgedSig, DecidedAtUnixMs: nowMs,
	}, nil); code != http.StatusUnauthorized {
		t.Fatalf("expected 401 forged signature, got %d", code)
	}
	if code := e.doJSON(http.MethodPost, "/api/v1/approvals/apr-c1/decide", alice.AccessToken, ApprovalDecideRequest{
		Allow: false, Scope: proto.ApprovalScopeWorkspace, ActorDeviceID: phoneNode.ID, Signature: validSig, DecidedAtUnixMs: nowMs,
	}, nil); code != http.StatusUnauthorized {
		t.Fatalf("expected 401 tampered allow flag, got %d", code)
	}
	if code := e.doJSON(http.MethodPost, "/api/v1/approvals/apr-c1/decide", alice.AccessToken, ApprovalDecideRequest{
		Allow: true, Scope: proto.ApprovalScopeWorkspace, Nonce: "wrong-nonce", ActorDeviceID: phoneNode.ID, Signature: validSig, DecidedAtUnixMs: nowMs,
	}, nil); code != http.StatusUnauthorized {
		t.Fatalf("expected 401 wrong nonce, got %d", code)
	}

	// 7. Clock skew > 5m (past and future) -> 401
	oldTs := baseNow.Add(-5*time.Minute - time.Second).UnixMilli()
	oldSig, _ := SignApprovalDecision(phonePriv, "apr-c1", true, proto.ApprovalScopeOnce, "nonce-c1", oldTs)
	if code := e.doJSON(http.MethodPost, "/api/v1/approvals/apr-c1/decide", alice.AccessToken, ApprovalDecideRequest{
		Allow: true, Scope: proto.ApprovalScopeOnce, ActorDeviceID: phoneNode.ID, Signature: oldSig, DecidedAtUnixMs: oldTs,
	}, nil); code != http.StatusUnauthorized {
		t.Fatalf("expected 401 stale timestamp, got %d", code)
	}
	futTs := baseNow.Add(5*time.Minute + time.Second).UnixMilli()
	futSig, _ := SignApprovalDecision(phonePriv, "apr-c1", true, proto.ApprovalScopeOnce, "nonce-c1", futTs)
	if code := e.doJSON(http.MethodPost, "/api/v1/approvals/apr-c1/decide", alice.AccessToken, ApprovalDecideRequest{
		Allow: true, Scope: proto.ApprovalScopeOnce, ActorDeviceID: phoneNode.ID, Signature: futSig, DecidedAtUnixMs: futTs,
	}, nil); code != http.StatusUnauthorized {
		t.Fatalf("expected 401 future timestamp, got %d", code)
	}

	// 8. Valid signed Tier C decision requesting scope=workspace succeeds AND downgrades to once!
	var decResp struct {
		OK              bool                `json:"ok"`
		Approval        ApprovalInfo        `json:"approval"`
		Scope           proto.ApprovalScope `json:"scope"`
		RequestedScope  proto.ApprovalScope `json:"requestedScope"`
		ScopeDowngraded bool                `json:"scopeDowngraded"`
		CommandID       string              `json:"commandId"`
		DeliveredVia    string              `json:"deliveredVia"`
	}
	if code := e.doJSON(http.MethodPost, "/api/v1/approvals/apr-c1/decide", alice.AccessToken, ApprovalDecideRequest{
		Allow:           true,
		Scope:           proto.ApprovalScopeWorkspace,
		Nonce:           "nonce-c1",
		Reason:          "checked manually token=sk-live-shouldredact123456",
		Source:          proto.DecisionUserMobile,
		ActorDeviceID:   phoneNode.ID,
		Signature:       validSig,
		DecidedAtUnixMs: nowMs,
	}, &decResp); code != http.StatusOK {
		t.Fatalf("valid Tier C decision failed: HTTP %d", code)
	}
	if decResp.Approval.Status != string(proto.ApprovalApproved) {
		t.Fatalf("expected status approved, got %s", decResp.Approval.Status)
	}
	if decResp.Scope != proto.ApprovalScopeOnce || decResp.RequestedScope != proto.ApprovalScopeWorkspace || !decResp.ScopeDowngraded {
		t.Fatalf("expected Tier C workspace->once downgrade, got %+v", decResp)
	}
	if strings.Contains(decResp.Approval.ReasonRedacted, "sk-live-shouldredact123456") {
		t.Fatalf("reason secret leaked: %s", decResp.Approval.ReasonRedacted)
	}
	if decResp.DeliveredVia != "inbox" || decResp.CommandID == "" {
		t.Fatalf("expected offline inbox delivery, got via=%s cmd=%s", decResp.DeliveredVia, decResp.CommandID)
	}

	// Verify silent APNs dismissal outbox row shares collapse-id apr_apr-c1.
	var dismissRow NotificationOutboxModel
	if err := e.srv.db.Where("approval_id = ? AND category = ?", "apr-c1", APNsCategoryApprovalDismiss).First(&dismissRow).Error; err != nil {
		t.Fatalf("expected silent dismissal outbox row: %v", err)
	}
	if dismissRow.CollapseID != "apr_apr-c1" {
		t.Fatalf("expected collapse_id apr_apr-c1, got %s", dismissRow.CollapseID)
	}
	var dismissMsg APNsOutboundMessage
	if err := json.Unmarshal([]byte(dismissRow.PayloadJSON), &dismissMsg); err != nil {
		t.Fatal(err)
	}
	if dismissMsg.PushType != "background" || dismissMsg.Priority != "5" {
		t.Fatalf("unexpected silent dismissal headers: %+v", dismissMsg)
	}

	// 9. Replaying the same valid signed request returns 409 Conflict!
	if code := e.doJSON(http.MethodPost, "/api/v1/approvals/apr-c1/decide", alice.AccessToken, ApprovalDecideRequest{
		Allow:           true,
		Scope:           proto.ApprovalScopeWorkspace,
		Nonce:           "nonce-c1",
		ActorDeviceID:   phoneNode.ID,
		Signature:       validSig,
		DecidedAtUnixMs: nowMs,
	}, nil); code != http.StatusConflict {
		t.Fatalf("expected 409 Conflict on replay, got %d", code)
	}

	// 10. Atomic CAS under concurrency: 8 goroutines race on the same pending approval.
	createApproval("apr-race", "nonce-race", 2, proto.PolicyTierBAsk, proto.RiskMedium, 5*time.Minute)
	allowSig, _ := SignApprovalDecision(phonePriv, "apr-race", true, proto.ApprovalScopeOnce, "nonce-race", nowMs)
	denySig, _ := SignApprovalDecision(phonePriv, "apr-race", false, proto.ApprovalScopeOnce, "nonce-race", nowMs)

	const racers = 8
	var okCount, conflictCount, otherCount atomic.Int32
	startCh := make(chan struct{})
	var wg sync.WaitGroup
	for i := 0; i < racers; i++ {
		wg.Add(1)
		allow := i%2 == 0
		sig := denySig
		if allow {
			sig = allowSig
		}
		go func(allow bool, sig string) {
			defer wg.Done()
			<-startCh
			code := e.doJSON(http.MethodPost, "/api/v1/approvals/apr-race/decide", alice.AccessToken, ApprovalDecideRequest{
				Allow:           allow,
				Scope:           proto.ApprovalScopeOnce,
				ActorDeviceID:   phoneNode.ID,
				Signature:       sig,
				DecidedAtUnixMs: nowMs,
			}, nil)
			switch code {
			case http.StatusOK:
				okCount.Add(1)
			case http.StatusConflict:
				conflictCount.Add(1)
			default:
				otherCount.Add(1)
			}
		}(allow, sig)
	}
	close(startCh)
	wg.Wait()
	if okCount.Load() != 1 || conflictCount.Load() != racers-1 || otherCount.Load() != 0 {
		t.Fatalf("atomic CAS failed: ok=%d conflict=%d other=%d", okCount.Load(), conflictCount.Load(), otherCount.Load())
	}

	// 11. Expired approval returns 410 Gone (with fresh valid signature).
	createApproval("apr-exp", "nonce-exp", 3, proto.PolicyTierBAsk, proto.RiskLow, 30*time.Second)
	clockMu.Lock()
	curNow = baseNow.Add(1 * time.Minute)
	expNowMs := curNow.UnixMilli()
	clockMu.Unlock()

	expSig, _ := SignApprovalDecision(phonePriv, "apr-exp", true, proto.ApprovalScopeOnce, "nonce-exp", expNowMs)
	if code := e.doJSON(http.MethodPost, "/api/v1/approvals/apr-exp/decide", alice.AccessToken, ApprovalDecideRequest{
		Allow:           true,
		Scope:           proto.ApprovalScopeOnce,
		ActorDeviceID:   phoneNode.ID,
		Signature:       expSig,
		DecidedAtUnixMs: expNowMs,
	}, nil); code != http.StatusGone {
		t.Fatalf("expected 410 Gone for expired approval, got %d", code)
	}
	// Regression (#146 M6): expiry UPDATE must commit on 410 Gone (not roll back with tx).
	var expAfter ApprovalModel
	if err := e.srv.db.First(&expAfter, "id = ?", "apr-exp").Error; err != nil {
		t.Fatal(err)
	}
	if expAfter.Status != string(proto.ApprovalExpired) || expAfter.DecisionSource != string(proto.DecisionTimeoutDeny) {
		t.Fatalf("expected apr-exp committed as expired/timeout_deny after 410, got status=%s source=%s", expAfter.Status, expAfter.DecisionSource)
	}

	// Regression (#146 M9e): verify requested_scope and effective_scope persisted for audit.
	var c1Row ApprovalModel
	if err := e.srv.db.First(&c1Row, "id = ?", "apr-c1").Error; err != nil {
		t.Fatal(err)
	}
	if c1Row.RequestedScope != string(proto.ApprovalScopeWorkspace) || c1Row.EffectiveScope != string(proto.ApprovalScopeOnce) {
		t.Fatalf("expected persisted requested=workspace effective=once, got requested=%q effective=%q", c1Row.RequestedScope, c1Row.EffectiveScope)
	}

	// Regression (#146 M8): unsent AI_APPROVAL_HIGH_RISK outbox row must be superseded (dead) after decide.
	var origOutbox NotificationOutboxModel
	if err := e.srv.db.Where("approval_id = ? AND category = ?", "apr-c1", APNsCategoryApprovalHighRisk).First(&origOutbox).Error; err != nil {
		t.Fatalf("expected original alert outbox row: %v", err)
	}
	if origOutbox.Status != OutboxStatusDead || origOutbox.LastError != "superseded by decision" {
		t.Fatalf("expected superseded dead alert outbox row, got status=%s last_error=%q", origOutbox.Status, origOutbox.LastError)
	}
}

func TestApprovalDecisionDeliveryOnlineWSAndOfflineInboxPullAck(t *testing.T) {
	e := newOfflineTestEnv(t, nil)
	alice := registerTestUser(t, e, "alice_dlv", "StrongPass123!")
	bob := registerTestUser(t, e, "bob_dlv", "StrongPass123!")

	targetNode, _, _ := registerSignedTestNode(t, e, alice.AccessToken, "alice-target")
	phoneNode, _, phonePriv := registerSignedTestNode(t, e, alice.AccessToken, "alice-phone")

	nowMs := time.Now().UTC().UnixMilli()
	ingestAndDecide := func(aprID, nonce string, seq int64, allow bool) (string, string) {
		t.Helper()
		if code := e.doJSON(http.MethodPost, "/api/v1/events/ingest", alice.AccessToken, EventIngestRequest{
			EventID:          "ev-" + aprID,
			SessionID:        "sess-dlv",
			NodeID:           targetNode.ID,
			Seq:              seq,
			Kind:             proto.EventApprovalRequested,
			AgentKind:        proto.AgentKindCodex,
			Source:           proto.IntegrationAdapterL1,
			TurnState:        proto.TurnStateWaitingApproval,
			OccurredAtUnixMs: nowMs,
			Approval: &ApprovalIngestPayload{
				ApprovalEnvelope: proto.ApprovalEnvelope{
					ApprovalID:      aprID,
					SessionID:       "sess-dlv",
					NodeID:          targetNode.ID,
					AgentKind:       proto.AgentKindCodex,
					ToolName:        "shell",
					RiskLevel:       proto.RiskMedium,
					PolicyTier:      proto.PolicyTierBAsk,
					Status:          proto.ApprovalPending,
					CreatedAtUnixMs: nowMs,
					ExpiresAtUnixMs: nowMs + 300_000,
				},
				Nonce: nonce,
			},
		}, nil); code != http.StatusOK {
			t.Fatalf("ingest %s failed: %d", aprID, code)
		}
		sig, err := SignApprovalDecision(phonePriv, aprID, allow, proto.ApprovalScopeOnce, nonce, nowMs)
		if err != nil {
			t.Fatal(err)
		}
		var out struct {
			CommandID    string `json:"commandId"`
			DeliveredVia string `json:"deliveredVia"`
		}
		if code := e.doJSON(http.MethodPost, "/api/v1/approvals/"+aprID+"/decide", alice.AccessToken, ApprovalDecideRequest{
			Allow:           allow,
			Scope:           proto.ApprovalScopeOnce,
			ActorDeviceID:   phoneNode.ID,
			Signature:       sig,
			DecidedAtUnixMs: nowMs,
		}, &out); code != http.StatusOK {
			t.Fatalf("decide %s failed: %d", aprID, code)
		}
		return out.CommandID, out.DeliveredVia
	}

	// 1. Offline pull + ack flow.
	cmd1, via1 := ingestAndDecide("apr-off-1", "n-off-1", 1, true)
	if via1 != "inbox" || cmd1 == "" {
		t.Fatalf("expected offline inbox delivery, got via=%s cmd=%s", via1, cmd1)
	}
	// Cross-account inbox pull forbidden.
	if code := e.doJSON(http.MethodGet, "/api/v1/nodes/"+targetNode.ID+"/inbox", bob.AccessToken, nil, nil); code != http.StatusForbidden {
		t.Fatalf("expected 403 cross-account node inbox, got %d", code)
	}

	var pullResp struct {
		Commands []NodeInboxCommandInfo `json:"commands"`
	}
	if code := e.doJSON(http.MethodGet, "/api/v1/nodes/"+targetNode.ID+"/inbox", alice.AccessToken, nil, &pullResp); code != http.StatusOK {
		t.Fatalf("pull inbox failed: %d", code)
	}
	if len(pullResp.Commands) != 1 || pullResp.Commands[0].ID != cmd1 || pullResp.Commands[0].Status != InboxCmdStatusDelivered {
		t.Fatalf("unexpected pulled commands: %+v", pullResp.Commands)
	}
	var payload ApprovalCommandPayload
	if err := json.Unmarshal(pullResp.Commands[0].Payload, &payload); err != nil {
		t.Fatal(err)
	}
	if payload.ApprovalID != "apr-off-1" || !payload.Allow || payload.DecisionSignature == "" {
		t.Fatalf("unexpected approval command payload: %+v", payload)
	}

	// Ack command.
	if code := e.doJSON(http.MethodPost, "/api/v1/nodes/"+targetNode.ID+"/inbox/"+cmd1+"/ack", alice.AccessToken, nil, nil); code != http.StatusOK {
		t.Fatalf("ack failed: %d", code)
	}
	if code := e.doJSON(http.MethodGet, "/api/v1/nodes/"+targetNode.ID+"/inbox", alice.AccessToken, nil, &pullResp); code != http.StatusOK {
		t.Fatalf("second pull failed: %d", code)
	}
	if len(pullResp.Commands) != 0 {
		t.Fatalf("expected 0 unacked commands after ack, got %d", len(pullResp.Commands))
	}

	// 2. Queue a second command while offline, then connect over /ws/signal (net.Pipe) and verify flush on reconnect!
	cmd2, via2 := ingestAndDecide("apr-off-2", "n-off-2", 2, false)
	if via2 != "inbox" {
		t.Fatalf("expected via=inbox, got %s", via2)
	}

	hdr := http.Header{"Authorization": {"Bearer " + alice.AccessToken}}
	ws, _, err := e.wsDialer.Dial(e.wsBase+"/ws/signal?nodeId="+targetNode.ID, hdr)
	if err != nil {
		t.Fatalf("dial /ws/signal over pipe failed: %v", err)
	}
	defer ws.Close()

	readUntilDecision := func(wantCmdID string) signalApprovalDecisionEnvelope {
		t.Helper()
		_ = ws.SetReadDeadline(time.Now().Add(3 * time.Second))
		for {
			_, raw, rerr := ws.ReadMessage()
			if rerr != nil {
				t.Fatalf("read ws waiting for %s: %v", wantCmdID, rerr)
			}
			var probe struct {
				Type string `json:"type"`
			}
			_ = json.Unmarshal(raw, &probe)
			if probe.Type == "approval_decision" {
				var env signalApprovalDecisionEnvelope
				if err := json.Unmarshal(raw, &env); err != nil {
					t.Fatal(err)
				}
				if env.CommandID == wantCmdID {
					return env
				}
			}
		}
	}

	flushed := readUntilDecision(cmd2)
	if flushed.Decision.ApprovalID != "apr-off-2" || flushed.Decision.Allow {
		t.Fatalf("unexpected flushed WS decision: %+v", flushed)
	}

	// 3. Live online delivery over /ws/signal.
	cmd3, via3 := ingestAndDecide("apr-live-3", "n-live-3", 3, true)
	if via3 != "ws" {
		t.Fatalf("expected live WS delivery (via=ws), got %s", via3)
	}
	live := readUntilDecision(cmd3)
	if live.Decision.ApprovalID != "apr-live-3" || !live.Decision.Allow {
		t.Fatalf("unexpected live WS decision: %+v", live)
	}
}

func TestNotificationOutboxDispatcherRetryBackoffDeadLetterAndCancel(t *testing.T) {
	e := newOfflineTestEnv(t, nil)
	base := time.Date(2026, 12, 7, 14, 0, 0, 0, time.UTC)

	deadRec := NotificationOutboxModel{
		ID:            "out-dead",
		UserID:        "u1",
		ApprovalID:    "apr-1",
		Category:      APNsCategoryApproval,
		CollapseID:    "apr_apr-1",
		PayloadJSON:   `{"pushType":"alert","priority":"10","payload":{}}`,
		Status:        OutboxStatusPending,
		Attempts:      0,
		NextAttemptAt: base,
		CreatedAt:     base,
	}
	recoverRec := NotificationOutboxModel{
		ID:            "out-recover",
		UserID:        "u1",
		ApprovalID:    "apr-2",
		Category:      APNsCategoryApproval,
		CollapseID:    "apr_apr-2",
		PayloadJSON:   `{"pushType":"alert","priority":"10","payload":{}}`,
		Status:        OutboxStatusPending,
		Attempts:      0,
		NextAttemptAt: base,
		CreatedAt:     base,
	}
	if err := e.srv.db.Create(&deadRec).Error; err != nil {
		t.Fatal(err)
	}
	if err := e.srv.db.Create(&recoverRec).Error; err != nil {
		t.Fatal(err)
	}

	var callsMu sync.Mutex
	calls := make(map[string]int)
	disp := NewNotificationOutboxDispatcher(e.srv.db, func(ctx context.Context, rec NotificationOutboxModel) error {
		callsMu.Lock()
		calls[rec.ID]++
		n := calls[rec.ID]
		callsMu.Unlock()
		if rec.ID == "out-recover" && n >= 3 {
			return nil
		}
		return errors.New("apns 503 with leaked Bearer topsecrettoken99999")
	})

	// Expected backoff schedule: 1s, 5s, 30s, 2m, then dead on attempt 5.
	expectedDelays := []time.Duration{1 * time.Second, 5 * time.Second, 30 * time.Second, 2 * time.Minute}
	cur := base

	for attempt := 1; attempt <= OutboxMaxAttempts; attempt++ {
		if _, err := disp.ProcessDue(context.Background(), cur); err != nil {
			t.Fatalf("attempt %d ProcessDue failed: %v", attempt, err)
		}
		var dRow NotificationOutboxModel
		e.srv.db.First(&dRow, "id = ?", "out-dead")
		if dRow.Attempts != attempt {
			t.Fatalf("attempt %d: expected attempts=%d, got %d", attempt, attempt, dRow.Attempts)
		}
		if strings.Contains(dRow.LastError, "topsecrettoken99999") {
			t.Fatalf("outbox last_error leaked bearer token: %s", dRow.LastError)
		}
		if attempt < OutboxMaxAttempts {
			if dRow.Status != OutboxStatusFailed {
				t.Fatalf("attempt %d: expected status=failed, got %s", attempt, dRow.Status)
			}
			wantNext := cur.Add(expectedDelays[attempt-1])
			if !dRow.NextAttemptAt.Equal(wantNext) {
				t.Fatalf("attempt %d: expected next_attempt_at=%v, got %v", attempt, wantNext, dRow.NextAttemptAt)
			}
			// Calling ProcessDue before next_attempt_at must NOT retry early.
			if processed, err := disp.ProcessDue(context.Background(), wantNext.Add(-time.Millisecond)); err != nil || processed != 0 {
				t.Fatalf("attempt %d: unexpected early retry processed=%d err=%v", attempt, processed, err)
			}
			cur = wantNext
		} else {
			if dRow.Status != OutboxStatusDead {
				t.Fatalf("attempt %d: expected status=dead, got %s", attempt, dRow.Status)
			}
		}
	}

	var rRow NotificationOutboxModel
	e.srv.db.First(&rRow, "id = ?", "out-recover")
	if rRow.Status != OutboxStatusSent || rRow.Attempts != 3 || rRow.LastError != "" {
		t.Fatalf("expected out-recover sent after 3 attempts with cleared error, got %+v", rRow)
	}

	// Dead rows must never be retried again.
	if processed, err := disp.ProcessDue(context.Background(), cur.Add(time.Hour)); err != nil || processed != 0 {
		t.Fatalf("expected 0 processed for dead/sent rows, got %d (err=%v)", processed, err)
	}

	// Cancelled context must abort without burning attempts.
	cancelRec := NotificationOutboxModel{
		ID:            "out-cancel",
		UserID:        "u1",
		Category:      APNsCategoryApproval,
		PayloadJSON:   `{"pushType":"alert","priority":"10","payload":{}}`,
		Status:        OutboxStatusPending,
		NextAttemptAt: base,
		CreatedAt:     base,
	}
	e.srv.db.Create(&cancelRec)
	cctx, cancel := context.WithCancel(context.Background())
	cancel()
	if _, err := disp.ProcessDue(cctx, base); !errors.Is(err, context.Canceled) {
		t.Fatalf("expected context.Canceled, got %v", err)
	}
	e.srv.db.First(&cancelRec, "id = ?", "out-cancel")
	if cancelRec.Attempts != 0 || cancelRec.Status != OutboxStatusPending {
		t.Fatalf("cancelled ProcessDue mutated row: %+v", cancelRec)
	}

	// Background loop starts and shuts down cleanly under -race.
	disp.SetPollInterval(10 * time.Millisecond)
	disp.SetShouldAutoDispatch(func() bool { return false })
	disp.Start()
	disp.Notify()
	disp.Close()
}

func TestAPNsThreeCategoriesSecretRedactionDismissAndLiveActivity(t *testing.T) {
	e := newOfflineTestEnv(t, nil)
	admin := registerTestUser(t, e, "apns_admin", "StrongPass123!")
	p8Priv, p8PEM := generateTestP8KeyPEM(t)

	// Configure APNs in server settings.
	if code := e.doJSON(http.MethodPut, "/api/v1/admin/settings", admin.AccessToken, proto.ServerSettings{
		AllowOpenRegistration: true,
		DefaultMaxNodes:       20,
		DefaultRelayKbpsCap:   4096,
		PublicServerURL:       "https://mesh.example.com",
		STUNPort1:             3478,
		STUNPort2:             3479,
		APNsEnabled:           true,
		APNsTeamID:            "TEAM123456",
		APNsKeyID:             "KEY9876543",
		APNsBundleID:          proto.DefaultIOSBundleID,
		APNsEnvironment:       "production",
		APNsPrivateKey:        p8PEM,
	}, nil); code != http.StatusOK {
		t.Fatalf("PUT settings failed: %d", code)
	}

	alertTok := strings.Repeat("1a", 32)
	liveTok := strings.Repeat("2b", 32)
	staleLiveTok := strings.Repeat("3c", 32)

	// Register one alert token and two live_activity_update tokens.
	if code := e.doJSON(http.MethodPost, "/api/v1/devices/push-token", admin.AccessToken, map[string]any{
		"deviceToken": alertTok,
		"bundleId":    proto.DefaultIOSBundleID,
		"platform":    "ios",
		"environment": "production",
		"deviceName":  "iPhone Alert",
	}, nil); code != http.StatusOK {
		t.Fatalf("register alert token failed: %d", code)
	}
	for _, tok := range []string{liveTok, staleLiveTok} {
		if code := e.doJSON(http.MethodPost, "/api/v1/devices/push-token", admin.AccessToken, map[string]any{
			"deviceToken": tok,
			"bundleId":    proto.DefaultIOSBundleID,
			"platform":    "ios",
			"environment": "production",
			"deviceName":  "iPhone Live",
			"tokenKind":   PushTokenKindLiveActivityUpdate,
			"activityId":  "act-1",
		}, nil); code != http.StatusOK {
			t.Fatalf("register live token failed: %d", code)
		}
	}

	type captured struct {
		Path       string
		Auth       string
		PushType   string
		Priority   string
		Topic      string
		CollapseID string
		Expiration string
		Body       []byte
	}
	var capMu sync.Mutex
	var got []captured
	mockClient := &http.Client{
		Transport: roundTripFunc(func(r *http.Request) (*http.Response, error) {
			b, _ := io.ReadAll(r.Body)
			_ = r.Body.Close()
			capMu.Lock()
			got = append(got, captured{
				Path:       r.URL.Path,
				Auth:       r.Header.Get("authorization"),
				PushType:   r.Header.Get("apns-push-type"),
				Priority:   r.Header.Get("apns-priority"),
				Topic:      r.Header.Get("apns-topic"),
				CollapseID: r.Header.Get("apns-collapse-id"),
				Expiration: r.Header.Get("apns-expiration"),
				Body:       b,
			})
			capMu.Unlock()
			status := http.StatusOK
			if strings.HasSuffix(r.URL.Path, "/"+staleLiveTok) {
				status = http.StatusGone
			}
			return &http.Response{
				StatusCode: status,
				Body:       io.NopCloser(strings.NewReader("")),
				Header:     make(http.Header),
			}, nil
		}),
	}
	e.srv.APNsNotifier().SetEndpointOverrides("https://api.push.apple.com", "https://api.sandbox.push.apple.com", mockClient)

	// 1. AllowedLockScreenActions strictly forbids APPROVE_ONCE on AI_APPROVAL_HIGH_RISK.
	for _, act := range AllowedLockScreenActions(APNsCategoryApprovalHighRisk) {
		if act == "APPROVE_ONCE" {
			t.Fatal("SECURITY VIOLATION: AI_APPROVAL_HIGH_RISK includes APPROVE_ONCE")
		}
	}

	// 2. Low/Medium AI_APPROVAL with multi-byte long command + secret -> redacted & <= 160 runes.
	longCmd := "run " + strings.Repeat("测", 200) + " sk-proj-supersecretkey1234567890"
	aprMsg, cat, err := BuildApprovalAPNsMessage(ApprovalAPNsInput{
		ApprovalID:     "id-low",
		WorkspaceID:    "ws-1",
		NodeID:         "n-1",
		SessionID:      "s-1",
		Nonce:          "nonce-1",
		AgentKind:      proto.AgentKindClaude,
		ToolName:       "shell",
		CommandPreview: longCmd,
		RiskLevel:      proto.RiskLow,
		PolicyTier:     proto.PolicyTierBAsk,
		ExpiresAtMs:    1765110000123,
	})
	if err != nil || cat != APNsCategoryApproval {
		t.Fatalf("BuildApprovalAPNsMessage(low) err=%v cat=%s", err, cat)
	}
	var aprPl APNsApprovalPayload
	if err := json.Unmarshal(aprMsg.Payload, &aprPl); err != nil {
		t.Fatal(err)
	}
	if utf8.RuneCountInString(aprPl.CommandPreviewRedacted) > apnsMaxPreviewRunes ||
		utf8.RuneCountInString(aprPl.APS.Alert.Body) > apnsMaxPreviewRunes {
		t.Fatalf("preview exceeded %d runes: preview=%d body=%d",
			apnsMaxPreviewRunes, utf8.RuneCountInString(aprPl.CommandPreviewRedacted), utf8.RuneCountInString(aprPl.APS.Alert.Body))
	}
	if aprPl.APS.Category != APNsCategoryApproval ||
		aprPl.APS.MutableContent != 1 ||
		aprPl.APS.InterruptionLevel != "time-sensitive" ||
		aprPl.APS.ThreadID != "sess_s-1" ||
		aprPl.Nonce != "nonce-1" {
		t.Fatalf("unexpected AI_APPROVAL aps fields: %+v", aprPl)
	}
	if err := e.srv.APNsNotifier().SendMessage(context.Background(), admin.User.ID, aprMsg); err != nil {
		t.Fatalf("SendMessage(AI_APPROVAL) failed: %v", err)
	}

	// 3. High-risk AI_APPROVAL_HIGH_RISK with generic lock-screen body option & APPROVE_ONCE injection guard.
	hiMsg, hiCat, err := BuildApprovalAPNsMessage(ApprovalAPNsInput{
		ApprovalID:            "id-hi",
		SessionID:             "s-1",
		AgentKind:             proto.AgentKindClaude,
		ToolName:              "shell",
		CommandPreview:        "echo APPROVE_ONCE && rm -rf /",
		RiskLevel:             proto.RiskCritical,
		PolicyTier:            proto.PolicyTierCEscalate,
		GenericLockScreenBody: true,
	})
	if err != nil || hiCat != APNsCategoryApprovalHighRisk {
		t.Fatalf("BuildApprovalAPNsMessage(high) err=%v cat=%s", err, hiCat)
	}
	if strings.Contains(string(hiMsg.Payload), "APPROVE_ONCE") || strings.Contains(string(hiMsg.Payload), "rm -rf") {
		t.Fatalf("high-risk generic payload leaked action/command: %s", string(hiMsg.Payload))
	}

	// Also verify non-generic high-risk payload scrubs literal APPROVE_ONCE.
	hiMsg2, _, err := BuildApprovalAPNsMessage(ApprovalAPNsInput{
		ApprovalID:     "id-hi-2",
		SessionID:      "s-1",
		ToolName:       "shell",
		CommandPreview: "echo APPROVE_ONCE && git push -f",
		RiskLevel:      proto.RiskHigh,
		PolicyTier:     proto.PolicyTierBAsk,
	})
	if err != nil {
		t.Fatal(err)
	}
	if strings.Contains(string(hiMsg2.Payload), "APPROVE_ONCE") {
		t.Fatalf("high-risk payload contained APPROVE_ONCE: %s", string(hiMsg2.Payload))
	}

	// 4. AUTOPILOT_SUMMARY push (interruption-level: active).
	sumMsg, err := BuildAutopilotSummaryAPNsMessage(AutopilotSummaryAPNsInput{
		RunID:             "run-42",
		WorkspaceID:       "ws-1",
		Summary:           "All 3 subtasks passed; token=ghp_1234567890abcdefABCDEF",
		Status:            "completed",
		CompletedCount:    3,
		TotalCount:        3,
		RetryCount:        1,
		AutoApprovedCount: 14,
	})
	if err != nil {
		t.Fatal(err)
	}
	var sumPl APNsAutopilotSummaryPayload
	if err := json.Unmarshal(sumMsg.Payload, &sumPl); err != nil {
		t.Fatal(err)
	}
	if sumPl.APS.Category != APNsCategoryAutopilotSummary || sumPl.APS.InterruptionLevel != "active" || sumPl.APS.MutableContent != 1 {
		t.Fatalf("unexpected AUTOPILOT_SUMMARY aps: %+v", sumPl.APS)
	}
	if strings.Contains(string(sumMsg.Payload), "ghp_1234567890abcdefABCDEF") {
		t.Fatalf("AUTOPILOT_SUMMARY leaked secret: %s", string(sumMsg.Payload))
	}
	if err := e.srv.APNsNotifier().SendMessage(context.Background(), admin.User.ID, sumMsg); err != nil {
		t.Fatal(err)
	}

	// 5. Silent dismissal push.
	disMsg, err := BuildApprovalDismissAPNsMessage("id-low", "s-1", "ws-1", "approved")
	if err != nil {
		t.Fatal(err)
	}
	if err := e.srv.APNsNotifier().SendMessage(context.Background(), admin.User.ID, disMsg); err != nil {
		t.Fatal(err)
	}

	// 6. ActivityKit Live Activity push (update + end; invalid event rejected).
	if _, err := BuildLiveActivityAPNsMessage(LiveActivityAPNsInput{Event: "bogus"}, time.Now()); err == nil {
		t.Fatal("expected error for invalid live activity event")
	}
	if err := e.srv.APNsNotifier().SendLiveActivityPush(context.Background(), admin.User.ID, LiveActivityAPNsInput{
		ActivityID: "act-1",
		Event:      "update",
		Timestamp:  1765110000,
		ContentState: LiveActivityContentState{
			SessionID:          "s-1",
			TitleRedacted:      "Auth refactor Bearer secretlive12345678",
			AgentKind:          "claude",
			TurnState:          "waiting_approval",
			WaitingCount:       1,
			ActiveSessionCount: 2,
		},
	}); err != nil {
		t.Fatalf("SendLiveActivityPush(update) failed: %v", err)
	}

	// Verify 410 staleLiveTok was auto-cleaned while liveTok and alertTok remain!
	var remaining []PushDeviceTokenModel
	e.srv.db.Where("user_id = ?", admin.User.ID).Find(&remaining)
	if len(remaining) != 2 {
		t.Fatalf("expected 2 remaining tokens after 410 cleanup, got %d", len(remaining))
	}

	// Send "end" event -> should hit ONLY liveTok (1 request).
	if err := e.srv.APNsNotifier().SendLiveActivityPush(context.Background(), admin.User.ID, LiveActivityAPNsInput{
		ActivityID:    "act-1",
		Event:         "end",
		Timestamp:     1765110060,
		DismissalDate: 1765110120,
		ContentState: LiveActivityContentState{
			SessionID:     "s-1",
			TitleRedacted: "Completed",
			AgentKind:     "claude",
			WaitingCount:  0,
		},
	}); err != nil {
		t.Fatalf("SendLiveActivityPush(end) failed: %v", err)
	}

	capMu.Lock()
	defer capMu.Unlock()
	// 1 alert + 1 summary + 1 dismiss + 2 live update (liveTok + staleLiveTok) + 1 live end = 6 requests.
	if len(got) != 6 {
		t.Fatalf("expected 6 APNs requests (strict token_kind isolation), got %d", len(got))
	}

	// Verify ES256 provider JWT signature on first request.
	tokStr := strings.TrimPrefix(got[0].Auth, "bearer ")
	parsedTok, err := jwt.Parse(tokStr, func(tok *jwt.Token) (any, error) {
		return &p8Priv.PublicKey, nil
	})
	if err != nil || !parsedTok.Valid {
		t.Fatalf("invalid ES256 APNs JWT: %v", err)
	}
	if got[0].CollapseID != "apr_id-low" || got[0].PushType != "alert" || got[0].Topic != proto.DefaultIOSBundleID {
		t.Fatalf("unexpected alert headers: %+v", got[0])
	}
	if got[2].PushType != "background" || got[2].Priority != "5" || got[2].CollapseID != "apr_id-low" {
		t.Fatalf("unexpected dismiss headers: %+v", got[2])
	}
	if got[3].PushType != "liveactivity" || got[3].Topic != proto.DefaultIOSBundleID+".push-type.liveactivity" {
		t.Fatalf("unexpected liveactivity update headers: %+v", got[3])
	}
	if strings.Contains(string(got[3].Body), "secretlive12345678") {
		t.Fatalf("liveactivity content-state leaked bearer token: %s", string(got[3].Body))
	}
	var laEnd APNsLiveActivityPayload
	if err := json.Unmarshal(got[5].Body, &laEnd); err != nil {
		t.Fatal(err)
	}
	if laEnd.APS.Event != "end" || laEnd.APS.Timestamp != 1765110060 || laEnd.APS.DismissalDate != 1765110120 {
		t.Fatalf("unexpected liveactivity end payload: %+v", laEnd)
	}

	// 7. Defense-in-depth ValidateAPNsPayloadNoRawSecrets rejects raw secrets.
	badSamples := []string{
		`{"body":"-----BEGIN PRIVATE KEY-----abc"}`,
		`{"body":"Authorization: Bearer eyJhbGciOiJIUzI1NiJ9.abcdef12.ghijkl34"}`,
		`{"body":"token sk-live-1234567890abcdef"}`,
		`{"body":"ghp_1234567890abcdef1234"}`,
		`{"body":"AKIAIOSFODNN7EXAMPLE"}`,
		`{"body":"https://user:secretpass@host.example.com/repo"}`,
	}
	for _, sample := range badSamples {
		if err := ValidateAPNsPayloadNoRawSecrets([]byte(sample)); err == nil {
			t.Fatalf("expected ValidateAPNsPayloadNoRawSecrets to reject %s", sample)
		}
	}

	// Regression (#146 Low): AUTOPILOT_SUMMARY action matches iOS VIEW_SUMMARY & autopilot deep link.
	actions := AllowedLockScreenActions(APNsCategoryAutopilotSummary)
	if len(actions) != 2 || actions[0] != "VIEW_SUMMARY" || actions[1] != "OPEN_TERMINAL" {
		t.Fatalf("unexpected AUTOPILOT_SUMMARY actions: %+v", actions)
	}
	fallbackSum, err := BuildAutopilotSummaryAPNsMessage(AutopilotSummaryAPNsInput{RunID: "r-9"})
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(string(fallbackSum.Payload), "airtty://autopilot/r-9") {
		t.Fatalf("expected airtty://autopilot/r-9 deepLink, got %s", string(fallbackSum.Payload))
	}
}

func TestInboxAndAPNsReviewHardeningRegressions(t *testing.T) {
	// WS reconnect expiry uses wall time rather than the injected HTTP clock.
	baseNow := time.Now().UTC()
	e := newOfflineTestEnv(t, nil)
	e.srv.SetClockForTest(func() time.Time { return baseNow })

	alice := registerTestUser(t, e, "alice_hrd", "StrongPass123!")
	bob := registerTestUser(t, e, "bob_hrd", "StrongPass123!")
	alicePhone, _, alicePhonePriv := registerSignedTestNode(t, e, alice.AccessToken, "alice-phone")

	nowMs := baseNow.UnixMilli()

	// H1: Cross-account WS injection via unclaimed nodeId later registered by Bob.
	const contestedNodeID = "contested-node-id-01"
	for i, aprID := range []string{"apr-claim-allow", "apr-claim-deny"} {
		if code := e.doJSON(http.MethodPost, "/api/v1/events/ingest", alice.AccessToken, EventIngestRequest{
			EventID:          "ev-" + aprID,
			SessionID:        "sess-claim",
			NodeID:           contestedNodeID,
			Seq:              int64(i + 1),
			Kind:             proto.EventApprovalRequested,
			AgentKind:        proto.AgentKindClaude,
			Source:           proto.IntegrationAdapterL1,
			TurnState:        proto.TurnStateWaitingApproval,
			OccurredAtUnixMs: nowMs,
			Approval: &ApprovalIngestPayload{
				ApprovalEnvelope: proto.ApprovalEnvelope{
					ApprovalID:      aprID,
					SessionID:       "sess-claim",
					NodeID:          contestedNodeID,
					AgentKind:       proto.AgentKindClaude,
					ToolName:        "shell",
					RiskLevel:       proto.RiskLow,
					PolicyTier:      proto.PolicyTierBAsk,
					Status:          proto.ApprovalPending,
					CreatedAtUnixMs: nowMs,
					ExpiresAtUnixMs: nowMs + 120_000,
				},
				Nonce: "n-" + aprID,
			},
		}, nil); code != http.StatusOK {
			t.Fatalf("ingest %s failed: %d", aprID, code)
		}
	}

	// Bob now registers the previously unclaimed nodeId and connects over /ws/signal.
	if code := e.doJSON(http.MethodPost, "/api/v1/nodes/register", bob.AccessToken, proto.RegisterNodeRequest{
		NodeID: contestedNodeID,
		Name:   "bob-claimed",
	}, nil); code != http.StatusOK {
		t.Fatalf("bob register contested node failed: %d", code)
	}
	bobWS, _, err := e.wsDialer.Dial(e.wsBase+"/ws/signal?nodeId="+contestedNodeID, http.Header{
		"Authorization": {"Bearer " + bob.AccessToken},
	})
	if err != nil {
		t.Fatalf("bob ws dial failed: %v", err)
	}
	defer bobWS.Close()
	// Drain initial peers_snapshot.
	_ = bobWS.SetReadDeadline(time.Now().Add(2 * time.Second))
	if _, _, err := bobWS.ReadMessage(); err != nil {
		t.Fatalf("bob ws read initial snapshot: %v", err)
	}

	// Direct SendApprovalDecision with Alice's userID against Bob's online node MUST return false.
	if e.srv.signal.SendApprovalDecision(alice.User.ID, contestedNodeID, "cmd-spoof", ApprovalCommandPayload{ApprovalID: "spoof"}, baseNow) {
		t.Fatal("SECURITY VIOLATION: SendApprovalDecision delivered frame to another user's WS connection")
	}

	// Alice approving apr-claim-allow targeting Bob's node MUST return 403 and NOT queue or inject.
	sigAllow, _ := SignApprovalDecision(alicePhonePriv, "apr-claim-allow", true, proto.ApprovalScopeOnce, "n-apr-claim-allow", nowMs)
	if code := e.doJSON(http.MethodPost, "/api/v1/approvals/apr-claim-allow/decide", alice.AccessToken, ApprovalDecideRequest{
		Allow: true, Scope: proto.ApprovalScopeOnce, ActorDeviceID: alicePhone.ID, Signature: sigAllow, DecidedAtUnixMs: nowMs,
	}, nil); code != http.StatusForbidden {
		t.Fatalf("expected 403 allowing approval for node claimed by another user, got %d", code)
	}

	// Alice denying apr-claim-deny resolves safely with deliveredVia=none and zero queued commands for Bob.
	sigDeny, _ := SignApprovalDecision(alicePhonePriv, "apr-claim-deny", false, proto.ApprovalScopeOnce, "n-apr-claim-deny", nowMs)
	var denyOut struct {
		DeliveredVia string `json:"deliveredVia"`
		CommandID    string `json:"commandId"`
	}
	if code := e.doJSON(http.MethodPost, "/api/v1/approvals/apr-claim-deny/decide", alice.AccessToken, ApprovalDecideRequest{
		Allow: false, Scope: proto.ApprovalScopeOnce, ActorDeviceID: alicePhone.ID, Signature: sigDeny, DecidedAtUnixMs: nowMs,
	}, &denyOut); code != http.StatusOK || denyOut.DeliveredVia != "none" || denyOut.CommandID != "" {
		t.Fatalf("expected safe orphan deny with deliveredVia=none, got code=%d out=%+v", code, denyOut)
	}
	var cmdCount int64
	e.srv.db.Model(&NodeInboxCommandModel{}).Where("target_node_id = ?", contestedNodeID).Count(&cmdCount)
	if cmdCount != 0 {
		t.Fatalf("expected 0 queued commands for contested node, got %d", cmdCount)
	}

	// H2: Raw APNs device token MUST NOT leak into notification_outbox.last_error on RoundTrip failure.
	_, p8PEM := generateTestP8KeyPEM(t)
	if code := e.doJSON(http.MethodPut, "/api/v1/admin/settings", alice.AccessToken, proto.ServerSettings{
		AllowOpenRegistration: true,
		DefaultMaxNodes:       20,
		DefaultRelayKbpsCap:   4096,
		APNsEnabled:           true,
		APNsTeamID:            "TEAM111111",
		APNsKeyID:             "KEY2222222",
		APNsBundleID:          proto.DefaultIOSBundleID,
		APNsEnvironment:       "production",
		APNsPrivateKey:        p8PEM,
	}, nil); code != http.StatusOK {
		t.Fatalf("PUT settings failed: %d", code)
	}
	secretDevTok := "deadbeef0123456789abcdef0123456789abcdef0123456789abcdef01234567"
	if code := e.doJSON(http.MethodPost, "/api/v1/devices/push-token", alice.AccessToken, map[string]any{
		"deviceToken": secretDevTok,
		"bundleId":    proto.DefaultIOSBundleID,
	}, nil); code != http.StatusOK {
		t.Fatalf("register alice push token failed: %d", code)
	}
	// H3: Bob attempting to upsert Alice's push token MUST get 403 Forbidden (no hijacking).
	if code := e.doJSON(http.MethodPost, "/api/v1/devices/push-token", bob.AccessToken, map[string]any{
		"deviceToken": secretDevTok,
		"bundleId":    proto.DefaultIOSBundleID,
		"tokenKind":   PushTokenKindLiveActivityUpdate,
		"activityId":  "hijack",
	}, nil); code != http.StatusForbidden {
		t.Fatalf("expected 403 cross-user push token takeover, got %d", code)
	}
	var tokRow PushDeviceTokenModel
	e.srv.db.First(&tokRow, "device_token = ?", secretDevTok)
	if tokRow.UserID != alice.User.ID || tokRow.TokenKind != PushTokenKindAlert {
		t.Fatalf("alice push token was mutated by bob: %+v", tokRow)
	}

	e.srv.APNsNotifier().SetEndpointOverrides("https://api.push.apple.com", "https://api.sandbox.push.apple.com", &http.Client{
		Transport: roundTripFunc(func(r *http.Request) (*http.Response, error) {
			return nil, errors.New("tls handshake timeout")
		}),
	})
	failOutbox := NotificationOutboxModel{
		ID:            "out-leak-check",
		UserID:        alice.User.ID,
		Category:      APNsCategoryApproval,
		PayloadJSON:   `{"pushType":"alert","priority":"10","tokenKind":"alert","payload":{"aps":{"alert":{"title":"t","body":"b"}}}}`,
		Status:        OutboxStatusPending,
		NextAttemptAt: baseNow,
		CreatedAt:     baseNow,
	}
	if err := e.srv.db.Create(&failOutbox).Error; err != nil {
		t.Fatal(err)
	}
	disp := NewNotificationOutboxDispatcher(e.srv.db, e.srv.APNsNotifier().SendOutboxRecord)
	if _, err := disp.ProcessDue(context.Background(), baseNow); err != nil {
		t.Fatalf("ProcessDue failed: %v", err)
	}
	e.srv.db.First(&failOutbox, "id = ?", "out-leak-check")
	if failOutbox.Status != OutboxStatusFailed || strings.Contains(strings.ToLower(failOutbox.LastError), secretDevTok) {
		t.Fatalf("APNs device token leaked into last_error or unexpected status: status=%s err=%q", failOutbox.Status, failOutbox.LastError)
	}

	// H5: GET /api/v1/inbox/pending JSON uses "occurredAtUnixMs" (matching proto.AgentEvent & Swift).
	var rawInbox map[string]any
	if code := e.doJSON(http.MethodGet, "/api/v1/inbox/pending", alice.AccessToken, nil, &rawInbox); code != http.StatusOK {
		t.Fatalf("GET inbox failed: %d", code)
	}
	evList, _ := rawInbox["events"].([]any)
	if len(evList) == 0 {
		t.Fatal("expected at least 1 event in inbox")
	}
	evObj := evList[0].(map[string]any)
	if _, ok := evObj["occurredAtUnixMs"]; !ok {
		t.Fatalf("expected occurredAtUnixMs key in inbox event JSON, got keys: %+v", evObj)
	}
	if _, legacy := evObj["occurredAtMs"]; legacy {
		t.Fatalf("unexpected legacy occurredAtMs key in inbox event JSON: %+v", evObj)
	}

	// M9a: Control characters rejected in identifiers & stripped from APNs collapse-id.
	if code := e.doJSON(http.MethodPost, "/api/v1/events/ingest", alice.AccessToken, EventIngestRequest{
		EventID:          "ev-bad\nline",
		SessionID:        "sess-1",
		Seq:              99,
		Kind:             proto.EventSessionStarted,
		AgentKind:        proto.AgentKindClaude,
		Source:           proto.IntegrationAdapterL1,
		TurnState:        proto.TurnStateIdle,
		OccurredAtUnixMs: nowMs,
	}, nil); code != http.StatusBadRequest {
		t.Fatalf("expected 400 for newline in eventId, got %d", code)
	}
	if cid := boundAPNsCollapseID("apr_foo\r\nX-Injected: 1"); strings.ContainsAny(cid, "\r\n") {
		t.Fatalf("collapse-id retained control chars: %q", cid)
	}

	// M9b & M9c: High-risk Tier B approval downgrades workspace -> once, and rejects decidedAtUnixMs >= expiresAtMs while live.
	if code := e.doJSON(http.MethodPost, "/api/v1/events/ingest", alice.AccessToken, EventIngestRequest{
		EventID:          "ev-high-tierb",
		SessionID:        "sess-high",
		NodeID:           alicePhone.ID,
		Seq:              1,
		Kind:             proto.EventApprovalRequested,
		AgentKind:        proto.AgentKindClaude,
		Source:           proto.IntegrationAdapterL1,
		TurnState:        proto.TurnStateWaitingApproval,
		OccurredAtUnixMs: nowMs,
		Approval: &ApprovalIngestPayload{
			ApprovalEnvelope: proto.ApprovalEnvelope{
				ApprovalID:      "apr-high-tierb",
				SessionID:       "sess-high",
				NodeID:          alicePhone.ID,
				AgentKind:       proto.AgentKindClaude,
				ToolName:        "shell",
				RiskLevel:       proto.RiskHigh,
				PolicyTier:      proto.PolicyTierBAsk,
				Status:          proto.ApprovalPending,
				CreatedAtUnixMs: nowMs,
				ExpiresAtUnixMs: nowMs + 60_000,
			},
			Nonce: "n-hi-b",
		},
	}, nil); code != http.StatusOK {
		t.Fatalf("ingest apr-high-tierb failed: %d", code)
	}
	fastTs := nowMs + 60_000 // within +/-5m skew, but >= expiresAtMs while approval is live
	fastSig, _ := SignApprovalDecision(alicePhonePriv, "apr-high-tierb", true, proto.ApprovalScopeWorkspace, "n-hi-b", fastTs)
	if code := e.doJSON(http.MethodPost, "/api/v1/approvals/apr-high-tierb/decide", alice.AccessToken, ApprovalDecideRequest{
		Allow: true, Scope: proto.ApprovalScopeWorkspace, ActorDeviceID: alicePhone.ID, Signature: fastSig, DecidedAtUnixMs: fastTs,
	}, nil); code != http.StatusBadRequest {
		t.Fatalf("expected 400 when decidedAtUnixMs >= expiresAtMs on live approval, got %d", code)
	}
	hiWSig, _ := SignApprovalDecision(alicePhonePriv, "apr-high-tierb", true, proto.ApprovalScopeWorkspace, "n-hi-b", nowMs)
	var hiOut struct {
		Scope           proto.ApprovalScope `json:"scope"`
		ScopeDowngraded bool                `json:"scopeDowngraded"`
		CommandID       string              `json:"commandId"`
	}
	if code := e.doJSON(http.MethodPost, "/api/v1/approvals/apr-high-tierb/decide", alice.AccessToken, ApprovalDecideRequest{
		Allow: true, Scope: proto.ApprovalScopeWorkspace, ActorDeviceID: alicePhone.ID, Signature: hiWSig, DecidedAtUnixMs: nowMs,
	}, &hiOut); code != http.StatusOK || hiOut.Scope != proto.ApprovalScopeOnce || !hiOut.ScopeDowngraded {
		t.Fatalf("expected high-risk Tier B workspace->once downgrade, got code=%d out=%+v", code, hiOut)
	}

	// M7: Re-flush unacked 'delivered' commands when node reconnects over /ws/signal.
	e.srv.db.Model(&NodeInboxCommandModel{}).Where("id = ?", hiOut.CommandID).Update("status", InboxCmdStatusDelivered)
	aliceWS, _, err := e.wsDialer.Dial(e.wsBase+"/ws/signal?nodeId="+alicePhone.ID, http.Header{
		"Authorization": {"Bearer " + alice.AccessToken},
	})
	if err != nil {
		t.Fatalf("alice ws dial failed: %v", err)
	}
	defer aliceWS.Close()
	_ = aliceWS.SetReadDeadline(time.Now().Add(2 * time.Second))
	// Signal reconnect uses wall time, so the fixture must still be unexpired there.
	// Read until the target arrives or the absolute deadline expires: snapshots,
	// metrics and older unacked commands may precede this decision.
	for i := 0; ; i++ {
		_, raw, err := aliceWS.ReadMessage()
		if err != nil {
			t.Fatalf("waiting for unacked delivered command %s on WS reconnect: %v", hiOut.CommandID, err)
		}
		var env signalApprovalDecisionEnvelope
		if err := json.Unmarshal(raw, &env); err != nil {
			t.Fatalf("decode reconnect message: %v", err)
		}
		t.Logf("reconnect message[%d]: type=%s commandId=%s", i+1, env.Type, env.CommandID)
		if i == 0 && env.Type != "peers_snapshot" {
			t.Fatalf("expected peers_snapshot first, got %s", env.Type)
		}
		if env.Type == "approval_decision" && env.CommandID == hiOut.CommandID {
			break
		}
	}

	// M10: Atomic ack (idempotent 200 on acked, 410 Gone on expired).
	if code := e.doJSON(http.MethodPost, "/api/v1/nodes/"+alicePhone.ID+"/inbox/"+hiOut.CommandID+"/ack", alice.AccessToken, nil, nil); code != http.StatusOK {
		t.Fatalf("first ack failed: %d", code)
	}
	if code := e.doJSON(http.MethodPost, "/api/v1/nodes/"+alicePhone.ID+"/inbox/"+hiOut.CommandID+"/ack", alice.AccessToken, nil, nil); code != http.StatusOK {
		t.Fatalf("idempotent second ack failed: %d", code)
	}
	expiredCmd := NodeInboxCommandModel{
		ID:           "cmd-expired-ack",
		UserID:       alice.User.ID,
		TargetNodeID: alicePhone.ID,
		Kind:         InboxCmdKindApprovalDecision,
		PayloadJSON:  `{}`,
		Status:       InboxCmdStatusQueued,
		ExpiresAtMs:  nowMs - 1,
		CreatedAt:    baseNow.Add(-time.Minute),
	}
	if err := e.srv.db.Create(&expiredCmd).Error; err != nil {
		t.Fatal(err)
	}
	if code := e.doJSON(http.MethodPost, "/api/v1/nodes/"+alicePhone.ID+"/inbox/cmd-expired-ack/ack", alice.AccessToken, nil, nil); code != http.StatusGone {
		t.Fatalf("expected 410 Gone acking expired command, got %d", code)
	}
	e.srv.db.First(&expiredCmd, "id = ?", "cmd-expired-ack")
	if expiredCmd.Status != InboxCmdStatusExpired {
		t.Fatalf("expected expired status persisted on 410 ack, got %s", expiredCmd.Status)
	}

	// H1 cascade scope: deleting Bob's node must NOT delete Alice's command referencing that nodeId.
	aliceOrphanCmd := NodeInboxCommandModel{
		ID:           "cmd-alice-scoped",
		UserID:       alice.User.ID,
		TargetNodeID: contestedNodeID,
		Kind:         InboxCmdKindApprovalDecision,
		PayloadJSON:  `{}`,
		Status:       InboxCmdStatusQueued,
		ExpiresAtMs:  nowMs + 60_000,
		CreatedAt:    baseNow,
	}
	if err := e.srv.db.Create(&aliceOrphanCmd).Error; err != nil {
		t.Fatal(err)
	}
	if code := e.doJSON(http.MethodDelete, "/api/v1/nodes/"+contestedNodeID, bob.AccessToken, nil, nil); code != http.StatusOK {
		t.Fatalf("bob delete contested node failed: %d", code)
	}
	var stillAlice int64
	e.srv.db.Model(&NodeInboxCommandModel{}).Where("id = ?", "cmd-alice-scoped").Count(&stillAlice)
	if stillAlice != 1 {
		t.Fatalf("bob deleting node removed alice's scoped inbox command row!")
	}

	// Low: isSQLiteMemoryDSN ignores path containing mode=memory unless in query string.
	if isSQLiteMemoryDSN("file:/tmp/mode=memory/airtty.db") {
		t.Fatal("path segment containing mode=memory must not be treated as in-memory DSN")
	}
	if !isSQLiteMemoryDSN("file:mem_x?bad=%ZZ&mode=memory") {
		t.Fatal("query param mode=memory should be detected even alongside malformed sibling query param")
	}

	// Low: Admin deleting user cascades the 5 new user-scoped tables.
	if code := e.doJSON(http.MethodPost, "/api/v1/workspaces/sync", bob.AccessToken, WorkspaceSyncRequest{
		ID:     "ws-bob-del",
		NodeID: contestedNodeID,
		Title:  "cleanup",
	}, nil); code != http.StatusOK {
		t.Fatalf("bob workspace sync failed: %d", code)
	}
	if code := e.doJSON(http.MethodDelete, "/api/v1/admin/users/"+bob.User.ID, alice.AccessToken, nil, nil); code != http.StatusOK {
		t.Fatalf("admin delete bob failed: %d", code)
	}
	var bobWSCount int64
	e.srv.db.Model(&WorkspaceModel{}).Where("user_id = ?", bob.User.ID).Count(&bobWSCount)
	if bobWSCount != 0 {
		t.Fatalf("expected bob workspaces cascaded on delete, got %d", bobWSCount)
	}
}

// TestAirTTYInboxReconnectReplayOrder is a minimal reconnect reproduction: the
// target is the fifth unacked command, beyond the old five-frame read limit.
func TestAirTTYInboxReconnectReplayOrder(t *testing.T) {
	e := newOfflineTestEnv(t, nil)
	alice := registerTestUser(t, e, "alice_replay", "StrongPass123!")
	node, _, _ := registerSignedTestNode(t, e, alice.AccessToken, "replay-node")
	now := time.Now().UTC()

	// Insert out of chronological order, mixing queued and delivered commands.
	// Distinct timestamps make the expected created_at ASC order unambiguous.
	for _, i := range []int{3, 1, 4, 0, 2} {
		status := InboxCmdStatusQueued
		if i%2 == 0 {
			status = InboxCmdStatusDelivered
		}
		cmd := NodeInboxCommandModel{
			ID:           fmt.Sprintf("cmd-replay-%d", i),
			UserID:       alice.User.ID,
			TargetNodeID: node.ID,
			Kind:         InboxCmdKindApprovalDecision,
			PayloadJSON:  fmt.Sprintf(`{"approvalId":"apr-replay-%d"}`, i),
			Status:       status,
			ExpiresAtMs:  now.Add(15 * time.Minute).UnixMilli(),
			CreatedAt:    now.Add(time.Duration(i-5) * time.Second),
		}
		if err := e.srv.db.Create(&cmd).Error; err != nil {
			t.Fatal(err)
		}
	}

	ws, _, err := e.wsDialer.Dial(e.wsBase+"/ws/signal?nodeId="+node.ID, http.Header{
		"Authorization": {"Bearer " + alice.AccessToken},
	})
	if err != nil {
		t.Fatal(err)
	}
	defer ws.Close()
	if err := ws.SetReadDeadline(time.Now().Add(2 * time.Second)); err != nil {
		t.Fatal(err)
	}
	next := 0
	for frame := 1; next < 5; frame++ {
		_, raw, err := ws.ReadMessage()
		if err != nil {
			t.Fatalf("waiting for replay command %d: %v", next, err)
		}
		var env signalApprovalDecisionEnvelope
		if err := json.Unmarshal(raw, &env); err != nil {
			t.Fatal(err)
		}
		t.Logf("reconnect message[%d]: type=%s commandId=%s", frame, env.Type, env.CommandID)
		if frame == 1 && env.Type != "peers_snapshot" {
			t.Fatalf("expected peers_snapshot first, got %s", env.Type)
		}
		if env.Type != "approval_decision" {
			continue
		}
		want := fmt.Sprintf("cmd-replay-%d", next)
		if env.CommandID != want {
			t.Fatalf("replay order: got %s, want %s (created_at ASC)", env.CommandID, want)
		}
		next++
	}
}
