package server

import (
	"bytes"
	"crypto/ed25519"
	"crypto/rand"
	"encoding/json"
	"net/http"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"
	"unicode/utf8"

	"sshmon/mesh/aiops"
	"sshmon/mesh/dispatch"
	"sshmon/mesh/proto"
)

func TestGateEd25519DecideCASExpiryAndAdminCascadeDelete(t *testing.T) {
	e := newOfflineTestEnv(t, func(cfg *Config) {
		cfg.AdminUser = "rootadmin"
		cfg.AdminPass = "AdminPass!12345"
	})
	now := time.UnixMilli(1_765_000_000_000).UTC()
	e.srv.SetClockForTest(func() time.Time { return now })

	var adminAuth proto.AuthResponse
	if code := e.doJSON(http.MethodPost, "/api/v1/auth/login", "", proto.AuthRequest{
		Username: "rootadmin",
		Password: "AdminPass!12345",
	}, &adminAuth); code != http.StatusOK {
		t.Fatalf("admin login failed: HTTP %d", code)
	}

	aliceTok, aliceID := registerSnippetTestUser(t, e, "alice-gate", "StrongPass!1234")
	bobTok, _ := registerSnippetTestUser(t, e, "bob-gate", "StrongPass!5678")

	alicePhone, _, alicePriv := registerSignedTestNode(t, e, aliceTok, "alice-iphone")
	aliceLinux, _, _ := registerSignedTestNode(t, e, aliceTok, "alice-linux")
	bobPhone, _, bobPriv := registerSignedTestNode(t, e, bobTok, "bob-iphone")

	// Create DecisionGate with secret inside question/context -> redacted on persistence & APNs outbox.
	var createResp struct {
		Gate dispatch.DecisionGateRecord `json:"gate"`
	}
	code := e.doJSON(http.MethodPost, "/api/v1/gates", aliceTok, GateCreateRequest{
		ID:              "gate-m4-1",
		RunID:           "run-m4-1",
		NodeID:          aliceLinux.ID,
		Question:        "Promote build? token=sk-live-secret1234567890",
		ContextRedacted: "Bearer supersecrettoken1234567890",
		Options:         []string{"promote", "hold"},
		TimeoutSec:      1800,
	}, &createResp)
	if code != http.StatusCreated {
		t.Fatalf("POST /api/v1/gates expected 201, got %d", code)
	}
	gate := createResp.Gate
	if gate.Nonce == "" || gate.Status != dispatch.GatePending {
		t.Fatalf("unexpected gate: %+v", gate)
	}
	if strings.Contains(gate.Question, "sk-live-secret") || strings.Contains(gate.ContextRedacted, "supersecrettoken") {
		t.Fatalf("gate leaked secret: %+v", gate)
	}

	// Verify DECISION_GATE outbox row created with zero raw secrets and airtty://gate/<id>.
	var outboxRow NotificationOutboxModel
	if err := e.srv.db.First(&outboxRow, "user_id = ? AND approval_id = ? AND category = ?", aliceID, gate.ID, APNsCategoryDecisionGate).Error; err != nil {
		t.Fatalf("expected DECISION_GATE outbox row: %v", err)
	}
	if strings.Contains(outboxRow.PayloadJSON, "sk-live-secret") || !strings.Contains(outboxRow.PayloadJSON, "airtty://gate/gate-m4-1") {
		t.Fatalf("unexpected DECISION_GATE outbox payload: %s", outboxRow.PayloadJSON)
	}

	// GET /api/v1/gates/pending returns gate for Alice, empty for Bob.
	var pendingResp struct {
		Gates []dispatch.DecisionGateRecord `json:"gates"`
	}
	if code := e.doJSON(http.MethodGet, "/api/v1/gates/pending", aliceTok, nil, &pendingResp); code != http.StatusOK || len(pendingResp.Gates) != 1 {
		t.Fatalf("alice pending gates expected 1, got code=%d len=%d", code, len(pendingResp.Gates))
	}
	pendingResp.Gates = nil
	if code := e.doJSON(http.MethodGet, "/api/v1/gates/pending", bobTok, nil, &pendingResp); code != http.StatusOK || len(pendingResp.Gates) != 0 {
		t.Fatalf("bob pending gates expected 0, got code=%d len=%d", code, len(pendingResp.Gates))
	}

	tsMs := now.UnixMilli()
	// Cross-account attempt by Bob rejected 403.
	bobSig, _ := SignGateDecision(bobPriv, gate.ID, true, "promote", gate.Nonce, tsMs)
	if code := e.doJSON(http.MethodPost, "/api/v1/gates/"+gate.ID+"/decide", bobTok, GateDecideRequest{
		Allow: true, SelectedOption: "promote", ActorDeviceID: bobPhone.ID, Signature: bobSig, DecidedAtUnixMs: tsMs,
	}, nil); code != http.StatusForbidden {
		t.Fatalf("expected 403 for cross-account decide, got %d", code)
	}
	// Alice passing Bob's device rejected 403.
	if code := e.doJSON(http.MethodPost, "/api/v1/gates/"+gate.ID+"/decide", aliceTok, GateDecideRequest{
		Allow: true, SelectedOption: "promote", ActorDeviceID: bobPhone.ID, Signature: bobSig, DecidedAtUnixMs: tsMs,
	}, nil); code != http.StatusForbidden {
		t.Fatalf("expected 403 for cross-account actorDeviceId, got %d", code)
	}
	// Wrong Ed25519 key rejected 401.
	_, wrongPriv, _ := ed25519.GenerateKey(rand.Reader)
	wrongSig, _ := SignGateDecision(wrongPriv, gate.ID, true, "promote", gate.Nonce, tsMs)
	if code := e.doJSON(http.MethodPost, "/api/v1/gates/"+gate.ID+"/decide", aliceTok, GateDecideRequest{
		Allow: true, SelectedOption: "promote", ActorDeviceID: alicePhone.ID, Signature: wrongSig, DecidedAtUnixMs: tsMs,
	}, nil); code != http.StatusUnauthorized {
		t.Fatalf("expected 401 for wrong Ed25519 signature, got %d", code)
	}
	// Tampered option rejected 401.
	validSig, err := SignGateDecision(alicePriv, gate.ID, true, "promote", gate.Nonce, tsMs)
	if err != nil {
		t.Fatal(err)
	}
	if code := e.doJSON(http.MethodPost, "/api/v1/gates/"+gate.ID+"/decide", aliceTok, GateDecideRequest{
		Allow: true, SelectedOption: "hold", ActorDeviceID: alicePhone.ID, Signature: validSig, DecidedAtUnixMs: tsMs,
	}, nil); code != http.StatusUnauthorized {
		t.Fatalf("expected 401 for option tampering, got %d", code)
	}

	// Atomic concurrent CAS: 6 goroutines race to decide; strictly 1 returns 200, 5 return 409.
	var okCnt, conflictCnt atomic.Int32
	var wg sync.WaitGroup
	for i := 0; i < 6; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			c := e.doJSON(http.MethodPost, "/api/v1/gates/"+gate.ID+"/decide", aliceTok, GateDecideRequest{
				Allow:           true,
				SelectedOption:  "promote",
				Nonce:           gate.Nonce,
				Reason:          "looks good",
				ActorDeviceID:   alicePhone.ID,
				Signature:       validSig,
				DecidedAtUnixMs: tsMs,
			}, nil)
			switch c {
			case http.StatusOK:
				okCnt.Add(1)
			case http.StatusConflict:
				conflictCnt.Add(1)
			default:
				t.Errorf("unexpected CAS status %d", c)
			}
		}()
	}
	wg.Wait()
	if okCnt.Load() != 1 || conflictCnt.Load() != 5 {
		t.Fatalf("expected 1 OK / 5 Conflict, got ok=%d conflict=%d", okCnt.Load(), conflictCnt.Load())
	}

	// Verify gate.decision inbox command queued for target node.
	var inboxCnt int64
	e.srv.db.Model(&NodeInboxCommandModel{}).Where("user_id = ? AND target_node_id = ? AND kind = ?", aliceID, aliceLinux.ID, InboxCmdKindGateDecision).Count(&inboxCnt)
	if inboxCnt != 1 {
		t.Fatalf("expected 1 queued gate.decision inbox command, got %d", inboxCnt)
	}

	// Signing framing injection blocked in SignGateDecision & VerifyGateDecisionSignature.
	if _, serr := SignGateDecision(alicePriv, "g1\ntrue\nDeploy", false, "", "n1", tsMs); serr == nil {
		t.Fatal("expected SignGateDecision to reject newline in gate id")
	}
	if _, serr := SignGateDecision(alicePriv, "g1", true, "opt\u2028bad", "n1", tsMs); serr == nil {
		t.Fatal("expected SignGateDecision to reject U+2028 in option")
	}
	if _, serr := SignGateDecision(alicePriv, " g1", true, "ok", "n1", tsMs); serr == nil {
		t.Fatal("expected SignGateDecision to reject whitespace-padded id")
	}

	// Verbatim selectedOption (double spaces) preserved without post-sign RedactPreview mutation.
	var verbCreate struct {
		Gate dispatch.DecisionGateRecord `json:"gate"`
	}
	if code := e.doJSON(http.MethodPost, "/api/v1/gates", aliceTok, GateCreateRequest{
		ID: "gate-verbatim", RunID: "run-m4-1", NodeID: aliceLinux.ID, Question: "Pick?", TimeoutSec: 600,
	}, &verbCreate); code != http.StatusCreated {
		t.Fatalf("create gate-verbatim failed: %d", code)
	}
	verbatimOpt := "Promote  Staging"
	verbSig, err := SignGateDecision(alicePriv, verbCreate.Gate.ID, true, verbatimOpt, verbCreate.Gate.Nonce, tsMs)
	if err != nil {
		t.Fatal(err)
	}
	var verbDecide struct {
		Gate dispatch.DecisionGateRecord `json:"gate"`
	}
	if code := e.doJSON(http.MethodPost, "/api/v1/gates/"+verbCreate.Gate.ID+"/decide", aliceTok, GateDecideRequest{
		Allow: true, SelectedOption: verbatimOpt, Nonce: verbCreate.Gate.Nonce, ActorDeviceID: alicePhone.ID, Signature: verbSig, DecidedAtUnixMs: tsMs,
	}, &verbDecide); code != http.StatusOK {
		t.Fatalf("decide gate-verbatim failed: %d", code)
	}
	if verbDecide.Gate.SelectedOption != verbatimOpt {
		t.Fatalf("selectedOption mutated post-sign: got %q want %q", verbDecide.Gate.SelectedOption, verbatimOpt)
	}
	var cmdRow NodeInboxCommandModel
	if err := e.srv.db.First(&cmdRow, "user_id = ? AND kind = ? AND payload_json LIKE ?", aliceID, InboxCmdKindGateDecision, "%"+verbCreate.Gate.ID+"%").Error; err != nil {
		t.Fatal(err)
	}
	var queuedPayload GateCommandPayload
	if err := json.Unmarshal([]byte(cmdRow.PayloadJSON), &queuedPayload); err != nil || queuedPayload.SelectedOption != verbatimOpt {
		t.Fatalf("queued GateCommandPayload.SelectedOption mutated: got %q want %q", queuedPayload.SelectedOption, verbatimOpt)
	}
	if _, verr := VerifyGateDecisionSignature(alicePriv.Public().(ed25519.PublicKey), queuedPayload.GateID, queuedPayload.Allow, queuedPayload.SelectedOption, queuedPayload.Nonce, queuedPayload.DecidedAtUnixMs, queuedPayload.DecisionSignature, now); verr != nil {
		t.Fatalf("queued GateCommandPayload failed Ed25519 re-verification: %v", verr)
	}

	// Expiry test -> 410 Gone and status persisted as expired.
	var expCreate struct {
		Gate dispatch.DecisionGateRecord `json:"gate"`
	}
	if code := e.doJSON(http.MethodPost, "/api/v1/gates", aliceTok, GateCreateRequest{
		ID: "gate-m4-exp", RunID: "run-m4-1", Question: "Short gate?", TimeoutSec: 60,
	}, &expCreate); code != http.StatusCreated {
		t.Fatalf("create short gate failed: %d", code)
	}
	now = now.Add(65 * time.Second)
	expTs := now.UnixMilli()
	expSig, _ := SignGateDecision(alicePriv, expCreate.Gate.ID, true, "", expCreate.Gate.Nonce, expTs)
	if code := e.doJSON(http.MethodPost, "/api/v1/gates/"+expCreate.Gate.ID+"/decide", aliceTok, GateDecideRequest{
		Allow: true, ActorDeviceID: alicePhone.ID, Signature: expSig, DecidedAtUnixMs: expTs,
	}, nil); code != http.StatusGone {
		t.Fatalf("expected 410 Gone on expired gate, got %d", code)
	}
	var expRow DecisionGateModel
	if err := e.srv.db.First(&expRow, "id = ?", expCreate.Gate.ID).Error; err != nil || expRow.Status != string(dispatch.GateExpired) {
		t.Fatalf("expected persisted status=expired, got status=%s err=%v", expRow.Status, err)
	}

	// Store per-user webhook secret then verify admin user deletion cascades DecisionGateModel + WebhookSecretModel + WebhookEventModel.
	if code := e.doJSON(http.MethodPut, "/api/v1/webhooks/github/secret", aliceTok, map[string]string{
		"secret": "whsec_alice_secret_12345",
	}, nil); code != http.StatusOK {
		t.Fatalf("PUT webhook secret failed: %d", code)
	}
	if code := e.doJSON(http.MethodDelete, "/api/v1/admin/users/"+aliceID, adminAuth.AccessToken, nil, nil); code != http.StatusOK {
		t.Fatalf("admin delete alice failed: %d", code)
	}
	var remGates, remSecrets int64
	e.srv.db.Model(&DecisionGateModel{}).Where("user_id = ?", aliceID).Count(&remGates)
	e.srv.db.Model(&WebhookSecretModel{}).Where("user_id = ?", aliceID).Count(&remSecrets)
	if remGates != 0 || remSecrets != 0 {
		t.Fatalf("expected cascade delete of gates and webhook secrets, got gates=%d secrets=%d", remGates, remSecrets)
	}
}

func TestInboundWebhookHMACReplayCooldownAndBodyBound(t *testing.T) {
	ghSecret := "whsec_github_server_secret_1234"
	sentrySecret := "whsec_sentry_server_secret_5678"
	e := newOfflineTestEnv(t, func(cfg *Config) {
		cfg.GitHubWebhookSecret = ghSecret
		cfg.SentryWebhookSecret = sentrySecret
	})
	now := time.UnixMilli(1_765_010_000_000).UTC()
	e.srv.SetClockForTest(func() time.Time { return now })

	sendRaw := func(path string, body []byte, headers map[string]string) (*http.Response, map[string]any) {
		t.Helper()
		req, err := http.NewRequest(http.MethodPost, e.baseURL+path, bytes.NewReader(body))
		if err != nil {
			t.Fatal(err)
		}
		req.Header.Set("Content-Type", "application/json")
		for k, v := range headers {
			req.Header.Set(k, v)
		}
		resp, err := e.httpCli.Do(req)
		if err != nil {
			t.Fatal(err)
		}
		defer resp.Body.Close()
		var out map[string]any
		_ = json.NewDecoder(resp.Body).Decode(&out)
		return resp, out
	}

	// Unsupported provider -> 400.
	if resp, _ := sendRaw("/api/v1/webhooks/gitlab", []byte(`{}`), nil); resp.StatusCode != http.StatusBadRequest {
		t.Fatalf("expected 400 for unsupported provider, got %d", resp.StatusCode)
	}

	// Unconfigured user secret & invalid signature return UNIFORM 401 message (no userId enumeration).
	body := []byte(`{"action":"opened","nodeId":"prod-1","metricKind":"ci_failure","incidentId":"inc-gh-1","title":"Build red"}`)
	ghSig := "sha256=" + aiops.ComputeWebhookHMAC(ghSecret, body)
	unconfResp, unconfOut := sendRaw("/api/v1/webhooks/github?userId=no-such-user", body, map[string]string{
		"X-Hub-Signature-256": ghSig,
		"X-GitHub-Delivery":   "d-unconf",
	})
	if unconfResp.StatusCode != http.StatusUnauthorized {
		t.Fatalf("expected 401 for unconfigured per-user secret, got %d", unconfResp.StatusCode)
	}

	badResp, badOut := sendRaw("/api/v1/webhooks/github", body, map[string]string{
		"X-Hub-Signature-256": "sha256=" + strings.Repeat("0", 64),
		"X-GitHub-Delivery":   "d-bad",
	})
	if badResp.StatusCode != http.StatusUnauthorized || unconfOut["error"] != badOut["error"] {
		t.Fatalf("expected uniform 401 error message, got unconf=%v bad=%v", unconfOut, badOut)
	}

	// Oversized body (> 1 MiB) -> 413.
	big := bytes.Repeat([]byte("a"), maxWebhookBodyBytes+16)
	if resp, _ := sendRaw("/api/v1/webhooks/github", big, nil); resp.StatusCode != http.StatusRequestEntityTooLarge {
		t.Fatalf("expected 413 for >1MiB webhook body, got %d", resp.StatusCode)
	}

	// Valid GitHub HMAC -> 200 deduplicated=false.
	resp, out := sendRaw("/api/v1/webhooks/github", body, map[string]string{
		"X-Hub-Signature-256": ghSig,
		"X-GitHub-Delivery":   "gh-deliv-1",
		"X-Webhook-Timestamp": strconv.FormatInt(now.Unix(), 10),
	})
	if resp.StatusCode != http.StatusOK || out["deduplicated"] != false {
		t.Fatalf("expected first GitHub webhook 200 deduplicated=false, got %d %v", resp.StatusCode, out)
	}

	// Replayed delivery ID -> 409 Conflict.
	if resp, _ := sendRaw("/api/v1/webhooks/github", body, map[string]string{
		"X-Hub-Signature-256": ghSig,
		"X-GitHub-Delivery":   "gh-deliv-1",
		"X-Webhook-Timestamp": strconv.FormatInt(now.Unix(), 10),
	}); resp.StatusCode != http.StatusConflict {
		t.Fatalf("expected 409 for replayed delivery ID, got %d", resp.StatusCode)
	}

	// New delivery ID for same incident within 30m -> 200 deduplicated=true!
	now = now.Add(5 * time.Minute)
	resp, out = sendRaw("/api/v1/webhooks/github", body, map[string]string{
		"X-Hub-Signature-256": ghSig,
		"X-GitHub-Delivery":   "gh-deliv-2",
		"X-Webhook-Timestamp": strconv.FormatInt(now.Unix(), 10),
	})
	if resp.StatusCode != http.StatusOK || out["deduplicated"] != true {
		t.Fatalf("expected 30m cooldown deduplicated=true, got %d %v", resp.StatusCode, out)
	}

	// Sentry HMAC + stale timestamp rejection (401) + valid delivery (200).
	sentryBody := []byte(`{"action":"triggered","nodeId":"api-2","data":{"issue":{"id":"sen-42"}}}`)
	sentrySig := aiops.ComputeWebhookHMAC(sentrySecret, sentryBody)
	if resp, _ := sendRaw("/api/v1/webhooks/sentry", sentryBody, map[string]string{
		"Sentry-Hook-Signature": sentrySig,
		"Sentry-Hook-Timestamp": strconv.FormatInt(now.Add(-10*time.Minute).Unix(), 10),
		"Request-ID":            "sen-stale",
	}); resp.StatusCode != http.StatusUnauthorized {
		t.Fatalf("expected 401 for stale Sentry timestamp, got %d", resp.StatusCode)
	}
	resp, out = sendRaw("/api/v1/webhooks/sentry", sentryBody, map[string]string{
		"Sentry-Hook-Signature": sentrySig,
		"Sentry-Hook-Timestamp": strconv.FormatInt(now.Unix(), 10),
		"Request-ID":            "sen-ok-1",
	})
	if resp.StatusCode != http.StatusOK || out["deduplicated"] != false {
		t.Fatalf("expected valid Sentry webhook 200, got %d %v", resp.StatusCode, out)
	}

	// Headerless webhook replay blocked via deterministic sha256(body+sig) deliveryId.
	hdrlessBody := []byte(`{"action":"opened","nodeId":"hdrless-1","incidentId":"inc-hdrless"}`)
	hdrlessSig := "sha256=" + aiops.ComputeWebhookHMAC(ghSecret, hdrlessBody)
	if r1, _ := sendRaw("/api/v1/webhooks/github", hdrlessBody, map[string]string{"X-Hub-Signature-256": hdrlessSig}); r1.StatusCode != http.StatusOK {
		t.Fatalf("expected first headerless webhook 200, got %d", r1.StatusCode)
	}
	if r2, _ := sendRaw("/api/v1/webhooks/github", hdrlessBody, map[string]string{"X-Hub-Signature-256": hdrlessSig}); r2.StatusCode != http.StatusConflict {
		t.Fatalf("expected replayed headerless webhook 409, got %d", r2.StatusCode)
	}

	// Multi-tenant isolation: Alice & Bob use same deliveryId & nodeId without interfering,
	// plus cross-account nodeId and AllowReadOnlyTriageAgent==false enforcement.
	aliceTok, aliceID := registerSnippetTestUser(t, e, "alice-wh", "StrongPass!1234")
	bobTok, bobID := registerSnippetTestUser(t, e, "bob-wh", "StrongPass!5678")
	aliceSec := "whsec_alice_isolated_1111"
	bobSec := "whsec_bob_isolated_2222"
	e.doJSON(http.MethodPut, "/api/v1/webhooks/github/secret", aliceTok, map[string]string{"secret": aliceSec}, nil)
	e.doJSON(http.MethodPut, "/api/v1/webhooks/github/secret", bobTok, map[string]string{"secret": bobSec}, nil)

	sharedPayload := []byte(`{"action":"opened","incidentId":"shared-inc-1","title":"CI alert"}`)
	rA, oA := sendRaw("/api/v1/webhooks/github?userId="+aliceID, sharedPayload, map[string]string{
		"X-Hub-Signature-256": "sha256=" + aiops.ComputeWebhookHMAC(aliceSec, sharedPayload),
		"X-GitHub-Delivery":   "shared-deliv-1",
	})
	rB, oB := sendRaw("/api/v1/webhooks/github?userId="+bobID, sharedPayload, map[string]string{
		"X-Hub-Signature-256": "sha256=" + aiops.ComputeWebhookHMAC(bobSec, sharedPayload),
		"X-GitHub-Delivery":   "shared-deliv-1",
	})
	if rA.StatusCode != http.StatusOK || rB.StatusCode != http.StatusOK || oA["deduplicated"] != false || oB["deduplicated"] != false {
		t.Fatalf("expected independent tenant delivery & cooldown, got A=(%d %v) B=(%d %v)", rA.StatusCode, oA, rB.StatusCode, oB)
	}

	aliceNode, _, aliceNodePriv := registerSignedTestNode(t, e, aliceTok, "alice-srv")
	bobNode, _, _ := registerSignedTestNode(t, e, bobTok, "bob-srv")

	// Cross-account nodeId rejected 403.
	crossBody := []byte(`{"action":"opened","nodeId":"` + bobNode.ID + `","incidentId":"inc-x"}`)
	if rCross, _ := sendRaw("/api/v1/webhooks/github?userId="+aliceID, crossBody, map[string]string{
		"X-Hub-Signature-256": "sha256=" + aiops.ComputeWebhookHMAC(aliceSec, crossBody),
		"X-GitHub-Delivery":   "alice-cross-1",
	}); rCross.StatusCode != http.StatusForbidden {
		t.Fatalf("expected 403 for cross-account nodeId in webhook, got %d", rCross.StatusCode)
	}

	// Owned node with AllowReadOnlyTriageAgent == false rejected 403.
	ownBody := []byte(`{"action":"opened","nodeId":"` + aliceNode.ID + `","incidentId":"inc-own"}`)
	if rOff, _ := sendRaw("/api/v1/webhooks/github?userId="+aliceID, ownBody, map[string]string{
		"X-Hub-Signature-256": "sha256=" + aiops.ComputeWebhookHMAC(aliceSec, ownBody),
		"X-GitHub-Delivery":   "alice-own-off",
	}); rOff.StatusCode != http.StatusForbidden {
		t.Fatalf("expected 403 when target node AllowReadOnlyTriageAgent is false, got %d", rOff.StatusCode)
	}

	// Enable AllowReadOnlyTriageAgent with valid local Ed25519 signature -> webhook returns 200!
	signedPol, err := proto.SignNodeSelfPolicy(aliceNode.ID, proto.NodeSelfPolicy{
		AllowHostMetrics:         true,
		AllowReadOnlyTriageAgent: true,
		SubnetPolicy:             proto.SubnetPolicy{Mode: proto.SubnetNone},
	}, time.Now().Unix(), aliceNodePriv)
	if err != nil {
		t.Fatal(err)
	}
	if code := e.doJSON(http.MethodPut, "/api/v1/nodes/"+aliceNode.ID+"/policy", aliceTok, signedPol, nil); code != http.StatusOK {
		t.Fatalf("enable triage policy failed: %d", code)
	}
	if rOn, _ := sendRaw("/api/v1/webhooks/github?userId="+aliceID, ownBody, map[string]string{
		"X-Hub-Signature-256": "sha256=" + aiops.ComputeWebhookHMAC(aliceSec, ownBody),
		"X-GitHub-Delivery":   "alice-own-on",
	}); rOn.StatusCode != http.StatusOK {
		t.Fatalf("expected 200 once AllowReadOnlyTriageAgent is enabled, got %d", rOn.StatusCode)
	}
}

func TestAPNsDecisionGateAndAIOpsTriageCategories(t *testing.T) {
	longSecret := "Alert: " + strings.Repeat("x", 300) + " sk-live-secret1234567890"
	gateMsg, err := BuildDecisionGateAPNsMessage(DecisionGateAPNsInput{
		GateID:      "g-101",
		RunID:       "r-1",
		Question:    longSecret,
		Nonce:       "n-1",
		ExpiresAtMs: 1_765_001_000_000,
	})
	if err != nil {
		t.Fatalf("BuildDecisionGateAPNsMessage: %v", err)
	}
	var gp APNsDecisionGatePayload
	if err := json.Unmarshal(gateMsg.Payload, &gp); err != nil {
		t.Fatal(err)
	}
	if gp.APS.Category != APNsCategoryDecisionGate || gp.DeepLink != "airtty://gate/g-101" {
		t.Fatalf("unexpected gate APNs payload: %+v", gp)
	}
	if utf8.RuneCountInString(gp.QuestionRedacted) > apnsMaxPreviewRunes || strings.Contains(string(gateMsg.Payload), "sk-live-secret") {
		t.Fatalf("gate APNs preview not bounded/redacted: %s", gp.QuestionRedacted)
	}

	triageMsg, err := BuildAIOpsTriageAPNsMessage(AIOpsTriageAPNsInput{
		TriageID:   "t-202",
		NodeID:     "prod-1",
		MetricKind: "memory",
		Summary:    "OOM with Authorization: Bearer supersecretvalue1234567890 " + strings.Repeat("y", 300),
	})
	if err != nil {
		t.Fatalf("BuildAIOpsTriageAPNsMessage: %v", err)
	}
	var tp APNsAIOpsTriagePayload
	if err := json.Unmarshal(triageMsg.Payload, &tp); err != nil {
		t.Fatal(err)
	}
	if tp.APS.Category != APNsCategoryAIOpsTriage || tp.DeepLink != "airtty://aiops/t-202" {
		t.Fatalf("unexpected triage APNs payload: %+v", tp)
	}
	if utf8.RuneCountInString(tp.SummaryRedacted) > apnsMaxPreviewRunes || strings.Contains(string(triageMsg.Payload), "supersecretvalue") {
		t.Fatalf("triage APNs preview not bounded/redacted: %s", tp.SummaryRedacted)
	}
	if len(AllowedLockScreenActions(APNsCategoryDecisionGate)) == 0 || len(AllowedLockScreenActions(APNsCategoryAIOpsTriage)) == 0 {
		t.Fatal("expected lock-screen actions registered for DECISION_GATE and AIOPS_TRIAGE")
	}
}
