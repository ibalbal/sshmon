package server

import (
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/json"
	"encoding/pem"
	"io"
	"math/big"
	"net/http"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/golang-jwt/jwt/v5"
	"github.com/google/uuid"
	"gorm.io/gorm"

	"sshmon/mesh/proto"
)

func registerTestUser(t *testing.T, e *testEnv, username, password string) proto.AuthResponse {
	t.Helper()
	var resp proto.AuthResponse
	code := e.doJSON(http.MethodPost, "/api/v1/auth/register", "", proto.AuthRequest{
		Username: username,
		Password: password,
	}, &resp)
	if code != http.StatusOK {
		t.Fatalf("register %s failed with HTTP %d", username, code)
	}
	return resp
}

func dialTestSignal(t *testing.T, e *testEnv, accessToken, nodeID string) *signalWSClient {
	t.Helper()
	hdr := http.Header{}
	hdr.Set("Authorization", "Bearer "+accessToken)
	wsURL := e.wsBase + "/ws/signal?nodeId=" + nodeID
	conn, _, err := e.wsDialer.Dial(wsURL, hdr)
	if err != nil {
		t.Fatalf("dial /ws/signal failed: %v", err)
	}
	cli := &signalWSClient{conn: conn, ch: make(chan proto.SignalEnvelope, 64)}
	go func() {
		defer close(cli.ch)
		for {
			var env proto.SignalEnvelope
			if err := conn.ReadJSON(&env); err != nil {
				return
			}
			cli.ch <- env
		}
	}()
	t.Cleanup(func() {
		_ = conn.Close()
	})
	return cli
}

type signalWSClient struct {
	conn interface {
		WriteJSON(v any) error
		Close() error
	}
	ch chan proto.SignalEnvelope
}

func (c *signalWSClient) waitType(t *testing.T, wantType string, timeout time.Duration) proto.SignalEnvelope {
	t.Helper()
	deadline := time.NewTimer(timeout)
	defer deadline.Stop()
	for {
		select {
		case env, ok := <-c.ch:
			if !ok {
				t.Fatalf("websocket closed while waiting for %q", wantType)
			}
			if env.Type == wantType {
				return env
			}
		case <-deadline.C:
			t.Fatalf("timed out waiting for signal envelope %q", wantType)
		}
	}
}

func TestSnapshotPoolRingBufferAdaptiveRateAndWatchCatalog(t *testing.T) {
	e := newTestEnv(t)

	// Register GORM write callbacks up front (before concurrent WebSockets start)
	// and enable counting once setup completes to prove ZERO DB disk writes during live metrics!
	var countWrites atomic.Bool
	var dbWrites atomic.Int64
	_ = e.srv.db.Callback().Create().Before("gorm:create").Register("test:count_create", func(tx *gorm.DB) {
		if countWrites.Load() {
			dbWrites.Add(1)
		}
	})
	_ = e.srv.db.Callback().Update().Before("gorm:update").Register("test:count_update", func(tx *gorm.DB) {
		if countWrites.Load() {
			dbWrites.Add(1)
		}
	})

	alice := registerTestUser(t, e, "alice", "Password123!")
	bob := registerTestUser(t, e, "bob", "Password123!")

	// Verify NodeHostUUID: passthrough for valid UUID, deterministic UUIDv5 for non-UUID node IDs.
	rawUUID := "F47AC10B-58CC-4372-A567-0E02B2C3D479"
	if got := NodeHostUUID(rawUUID); got != strings.ToLower(rawUUID) {
		t.Fatalf("expected canonical UUID %s, got %s", strings.ToLower(rawUUID), got)
	}
	expectedDeterministic := uuid.NewSHA1(uuid.NameSpaceOID, []byte("sshmon-node:custom-node-1")).String()
	if got := NodeHostUUID("custom-node-1"); got != expectedDeterministic {
		t.Fatalf("expected deterministic UUIDv5 %s, got %s", expectedDeterministic, got)
	}

	// Register a non-UUID netd node owned by Bob and share it with Alice (AllowHostMetrics=true).
	var bobNode proto.NodeInfo
	if code := e.doJSON(http.MethodPost, "/api/v1/nodes/register", bob.AccessToken, proto.RegisterNodeRequest{
		NodeID:    "custom-node-1",
		Name:      "Bob Shared Linux",
		Hostname:  "bob-linux",
		OSType:    "linux",
		PublicKey: "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=",
		Policy:    proto.NodeSelfPolicy{AllowHostMetrics: true},
	}, &bobNode); code != http.StatusOK {
		t.Fatalf("register bob node failed: %d", code)
	}

	var shareCode proto.ShareCodeInfo
	if code := e.doJSON(http.MethodPost, "/api/v1/shares", bob.AccessToken, proto.CreateShareRequest{
		NodeID:           bobNode.ID,
		AllowHostMetrics: true,
	}, &shareCode); code != http.StatusOK {
		t.Fatalf("create share failed: %d", code)
	}
	var grant proto.ShareGrantInfo
	if code := e.doJSON(http.MethodPost, "/api/v1/shares/redeem", alice.AccessToken, proto.RedeemShareRequest{
		Code: shareCode.Code,
	}, &grant); code != http.StatusOK {
		t.Fatalf("redeem share failed: %d", code)
	}

	// Register Alice's own netd node and connect both nodes to /ws/signal.
	aliceNodeUUID := uuid.NewString()
	var aliceNode proto.NodeInfo
	if code := e.doJSON(http.MethodPost, "/api/v1/nodes/register", alice.AccessToken, proto.RegisterNodeRequest{
		NodeID:    aliceNodeUUID,
		Name:      "Alice Mac Node",
		Hostname:  "alice-mac",
		OSType:    "darwin",
		PublicKey: "BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB=",
		Policy:    proto.NodeSelfPolicy{AllowHostMetrics: true},
	}, &aliceNode); code != http.StatusOK {
		t.Fatalf("register alice node failed: %d", code)
	}

	aliceWS := dialTestSignal(t, e, alice.AccessToken, aliceNodeUUID)
	_ = aliceWS.waitType(t, "peers_snapshot", 2*time.Second)

	bobWS := dialTestSignal(t, e, bob.AccessToken, bobNode.ID)
	_ = bobWS.waitType(t, "peers_snapshot", 2*time.Second)

	// Wait for initial WS connect peer_update broadcast, then enable DB write counter!
	_ = aliceWS.waitType(t, "peer_update", 2*time.Second)
	dbWrites.Store(0)
	countWrites.Store(true)
	defer countWrites.Store(false)

	pureSSHHostID := uuid.NewString()
	baseMS := time.Now().Add(-40 * time.Second).UnixMilli()

	// Report 35 consecutive non-alerting samples -> verify 30-point ring buffer & idle 15s interval!
	var lastReportResp proto.SnapshotReportResponse
	for i := 0; i < 35; i++ {
		ts := proto.EpochMillis(baseMS + int64(i)*1000)
		cpu := float64(10 + i) // 10..44% (below 90% alert threshold)
		mem := float64(30 + i) // 30..64%
		disk := 48.2
		rx := 2400000.0
		tx := 186000.0
		temp := 52.0

		code := e.doJSON(http.MethodPost, "/api/v1/snapshots/report", alice.AccessToken, proto.SnapshotReportRequest{
			SourceNodeID: aliceNodeUUID,
			Hosts: []proto.ScalarHostSnapshot{
				{
					HostID:                pureSSHHostID,
					Name:                  "Prod Pure SSH",
					Status:                proto.SnapshotStatusConnected,
					SampledAt:             &ts,
					CPUPercent:            &cpu,
					MemoryPercent:         &mem,
					DiskPercent:           &disk,
					ReceiveBytesPerSecond: &rx,
					SendBytesPerSecond:    &tx,
					TemperatureCelsius:    &temp,
				},
			},
		}, &lastReportResp)
		if code != http.StatusOK {
			t.Fatalf("report snapshots iter %d failed: %d", i, code)
		}
	}

	if !lastReportResp.OK || lastReportResp.NextIntervalSeconds != 15 {
		t.Fatalf("expected idle nextIntervalSeconds=15, got %+v", lastReportResp)
	}

	// Send /ws/signal "metrics" piggyback from both Alice's node and Bob's shared node.
	nodeCPU := 28.5
	nodeMem := 54.0
	nodeDisk := 41.0
	if err := aliceWS.conn.WriteJSON(proto.SignalEnvelope{
		Type: "metrics",
		Metrics: &proto.NodeMetricsPayload{
			CPUPercent:    &nodeCPU,
			MemoryPercent: &nodeMem,
			DiskPercent:   &nodeDisk,
		},
	}); err != nil {
		t.Fatalf("alice ws write metrics: %v", err)
	}
	sharedCPU := 33.2
	sharedMem := 62.5
	if err := bobWS.conn.WriteJSON(proto.SignalEnvelope{
		Type: "metrics",
		Metrics: &proto.NodeMetricsPayload{
			CPUPercent:    &sharedCPU,
			MemoryPercent: &sharedMem,
		},
	}); err != nil {
		t.Fatalf("bob ws write metrics: %v", err)
	}

	// Wait briefly for async WebSocket read loop to process metrics in memory.
	deadline := time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) {
		if _, _, ok := e.srv.SnapshotPool().getHostWithSource(bob.User.ID, expectedDeterministic); ok {
			break
		}
		time.Sleep(15 * time.Millisecond)
	}

	if writes := dbWrites.Load(); writes != 0 {
		t.Fatalf("expected ZERO DB writes during 35 HTTP + 2 WS live metric updates, got %d", writes)
	}

	// Poll GET /v1/snapshots as Alice -> verify WatchCatalog JSON contract AND adaptive 3s rate switch!
	req, _ := http.NewRequest(http.MethodGet, e.baseURL+"/v1/snapshots", nil)
	req.Header.Set("Authorization", "Bearer "+alice.AccessToken)
	httpResp, err := e.httpCli.Do(req)
	if err != nil {
		t.Fatalf("GET /v1/snapshots error: %v", err)
	}
	rawBody, _ := io.ReadAll(httpResp.Body)
	_ = httpResp.Body.Close()
	if httpResp.StatusCode != http.StatusOK {
		t.Fatalf("GET /v1/snapshots HTTP %d: %s", httpResp.StatusCode, string(rawBody))
	}

	// Verify exact JSON keys required by Sources/SSHMonShared/WatchSnapshotContract.swift
	var rawCatalog map[string]any
	if err := json.Unmarshal(rawBody, &rawCatalog); err != nil {
		t.Fatalf("unmarshal raw WatchCatalog: %v", err)
	}
	if int(rawCatalog["schemaVersion"].(float64)) != 1 {
		t.Fatalf("expected schemaVersion=1, got %v", rawCatalog["schemaVersion"])
	}
	if rawCatalog["generatedAt"].(float64) < 1_700_000_000_000 {
		t.Fatalf("expected millisecond generatedAt, got %v", rawCatalog["generatedAt"])
	}
	rawHosts := rawCatalog["hosts"].([]any)
	if len(rawHosts) != 3 {
		t.Fatalf("expected 3 merged hosts (1 pure SSH + 1 owned netd + 1 shared netd), got %d: %s", len(rawHosts), string(rawBody))
	}
	for _, rh := range rawHosts {
		hm := rh.(map[string]any)
		if _, hasCapitalHostID := hm["hostID"]; !hasCapitalHostID {
			t.Fatalf("expected exact key 'hostID' (capital ID) in host JSON: %v", hm)
		}
		if int(hm["schemaVersion"].(float64)) != 1 {
			t.Fatalf("expected host schemaVersion=1: %v", hm)
		}
		if hm["cpuHistory"] == nil || hm["memoryHistory"] == nil {
			t.Fatalf("cpuHistory and memoryHistory must be non-null arrays: %v", hm)
		}
	}

	var catalog proto.WatchCatalog
	if err := json.Unmarshal(rawBody, &catalog); err != nil {
		t.Fatal(err)
	}
	byID := make(map[string]proto.HostSnapshot)
	for _, h := range catalog.Hosts {
		byID[h.HostID] = h
	}

	sshSnap, ok := byID[pureSSHHostID]
	if !ok {
		t.Fatalf("missing pure SSH host %s in catalog", pureSSHHostID)
	}
	if len(sshSnap.CPUHistory) != 30 || len(sshSnap.MemoryHistory) != 30 {
		t.Fatalf("expected 30-point ring buffer, got cpu=%d mem=%d", len(sshSnap.CPUHistory), len(sshSnap.MemoryHistory))
	}
	if *sshSnap.CPUHistory[0].Value != 15.0 || *sshSnap.CPUHistory[29].Value != 44.0 {
		t.Fatalf("expected oldest retained cpu=15.0 newest=44.0, got first=%v last=%v", *sshSnap.CPUHistory[0].Value, *sshSnap.CPUHistory[29].Value)
	}

	sharedSnap, ok := byID[expectedDeterministic]
	if !ok || sharedSnap.CPUPercent == nil || *sharedSnap.CPUPercent != 33.2 {
		t.Fatalf("expected shared netd node %s with cpu=33.2, got %+v", expectedDeterministic, sharedSnap)
	}

	// Both Alice's node and Bob's shared node should immediately receive metrics_rate=3!
	rateEnvAlice := aliceWS.waitType(t, "metrics_rate", 2*time.Second)
	if rateEnvAlice.IntervalSeconds != 3 {
		t.Fatalf("expected alice metrics_rate=3, got %+v", rateEnvAlice)
	}
	rateEnvBob := bobWS.waitType(t, "metrics_rate", 2*time.Second)
	if rateEnvBob.IntervalSeconds != 3 {
		t.Fatalf("expected bob shared node metrics_rate=3, got %+v", rateEnvBob)
	}

	// Next POST /api/v1/snapshots/report within 30s must also return nextIntervalSeconds=3!
	if code := e.doJSON(http.MethodPost, "/api/v1/snapshots/report", alice.AccessToken, proto.SnapshotReportRequest{
		SourceNodeID: aliceNodeUUID,
		Hosts:        []proto.ScalarHostSnapshot{},
	}, &lastReportResp); code != http.StatusOK || lastReportResp.NextIntervalSeconds != 3 {
		t.Fatalf("expected active nextIntervalSeconds=3, got code=%d resp=%+v", code, lastReportResp)
	}

	// Still ZERO DB disk writes after viewer poll + adaptive rate push!
	if writes := dbWrites.Load(); writes != 0 {
		t.Fatalf("expected ZERO DB writes after GET /v1/snapshots poll, got %d", writes)
	}
}

func TestWatchTokenLifecycleAndReadOnlyScoping(t *testing.T) {
	e := newTestEnv(t)
	alice := registerTestUser(t, e, "watchuser", "Password123!")

	var tok1 proto.WatchTokenResponse
	if code := e.doJSON(http.MethodPost, "/api/v1/watch/token", alice.AccessToken, nil, &tok1); code != http.StatusOK {
		t.Fatalf("create watch token failed: %d", code)
	}
	if !strings.HasPrefix(tok1.Token, "smw_") || len(tok1.Token) != 52 {
		t.Fatalf("expected smw_<48hex> token of length 52, got %q (len=%d)", tok1.Token, len(tok1.Token))
	}

	// Verify raw token is NEVER stored in DB, only SHA-256 hash.
	var stored WatchTokenModel
	if err := e.srv.db.Where("user_id = ? AND revoked = ?", alice.User.ID, false).First(&stored).Error; err != nil {
		t.Fatalf("query stored watch token: %v", err)
	}
	if stored.TokenHash == tok1.Token || stored.TokenHash != hashWatchToken(tok1.Token) {
		t.Fatalf("expected SHA-256 hash stored in DB, got %q", stored.TokenHash)
	}

	// Both /v1/snapshots and /api/v1/watch/snapshots accept Bearer smw_<48hex>
	var cat proto.WatchCatalog
	if code := e.doJSON(http.MethodGet, "/v1/snapshots", tok1.Token, nil, &cat); code != http.StatusOK {
		t.Fatalf("GET /v1/snapshots with watch token failed: %d", code)
	}
	if code := e.doJSON(http.MethodGet, "/api/v1/watch/snapshots", tok1.Token, nil, &cat); code != http.StatusOK {
		t.Fatalf("GET /api/v1/watch/snapshots with watch token failed: %d", code)
	}

	// Non-snapshot endpoints MUST reject smw_ watch token with 401!
	if code := e.doJSON(http.MethodGet, "/api/v1/nodes", tok1.Token, nil, nil); code != http.StatusUnauthorized {
		t.Fatalf("expected 401 when using watch token on /api/v1/nodes, got %d", code)
	}
	if code := e.doJSON(http.MethodPost, "/api/v1/watch/token", tok1.Token, nil, nil); code != http.StatusUnauthorized {
		t.Fatalf("expected 401 when using watch token on POST /api/v1/watch/token, got %d", code)
	}

	// Rotate watch token -> old token immediately rejected, new token accepted
	var tok2 proto.WatchTokenResponse
	if code := e.doJSON(http.MethodPost, "/api/v1/watch/token", alice.AccessToken, nil, &tok2); code != http.StatusOK {
		t.Fatalf("rotate watch token failed: %d", code)
	}
	if tok2.Token == tok1.Token {
		t.Fatal("expected rotated token to differ from previous token")
	}
	if code := e.doJSON(http.MethodGet, "/v1/snapshots", tok1.Token, nil, nil); code != http.StatusUnauthorized {
		t.Fatalf("expected old rotated watch token to return 401, got %d", code)
	}
	if code := e.doJSON(http.MethodGet, "/v1/snapshots", tok2.Token, nil, &cat); code != http.StatusOK {
		t.Fatalf("expected new watch token to return 200, got %d", code)
	}

	// Revoke via DELETE /api/v1/watch/token
	if code := e.doJSON(http.MethodDelete, "/api/v1/watch/token", alice.AccessToken, nil, nil); code != http.StatusOK {
		t.Fatalf("DELETE /api/v1/watch/token failed: %d", code)
	}
	if code := e.doJSON(http.MethodGet, "/v1/snapshots", tok2.Token, nil, nil); code != http.StatusUnauthorized {
		t.Fatalf("expected revoked watch token to return 401, got %d", code)
	}
}

type captureNotifier struct {
	mu     sync.Mutex
	events []AlertNotification
	ch     chan AlertNotification
}

func newCaptureNotifier() *captureNotifier {
	return &captureNotifier{ch: make(chan AlertNotification, 32)}
}

func (n *captureNotifier) Name() string { return "capture-test" }

func (n *captureNotifier) Notify(_ context.Context, _ string, ev AlertNotification) error {
	n.mu.Lock()
	n.events = append(n.events, ev)
	n.mu.Unlock()
	select {
	case n.ch <- ev:
	default:
	}
	return nil
}

func TestAlertEngineHysteresisCooldownOfflineAndPluggableNotifier(t *testing.T) {
	e := newTestEnv(t)
	alice := registerTestUser(t, e, "alertuser", "Password123!")

	capNotifier := newCaptureNotifier()
	e.srv.AlertEngine().RegisterNotifier(capNotifier)

	// Verify GET & PUT /api/v1/alerts/rules
	var rules proto.AlertRulesConfig
	if code := e.doJSON(http.MethodGet, "/api/v1/alerts/rules", alice.AccessToken, nil, &rules); code != http.StatusOK {
		t.Fatalf("GET /api/v1/alerts/rules failed: %d", code)
	}
	if rules.CPUThreshold != 90 || rules.ConsecutiveSamples != 3 || rules.CooldownSeconds != 300 || rules.OfflineSeconds != 30 {
		t.Fatalf("unexpected default rules: %+v", rules)
	}

	// Customize CPU threshold to 80% (recovery 75%) via PUT /api/v1/alerts/rules
	if code := e.doJSON(http.MethodPut, "/api/v1/alerts/rules", alice.AccessToken, map[string]any{
		"cpuThreshold":    80.0,
		"cooldownSeconds": 300,
	}, &rules); code != http.StatusOK || rules.CPUThreshold != 80.0 {
		t.Fatalf("PUT /api/v1/alerts/rules failed: code=%d rules=%+v", code, rules)
	}

	hostID := uuid.NewString()
	t0 := time.Date(2026, 11, 18, 16, 0, 0, 0, time.UTC)

	feedCPU := func(offsetSec int, sampleOffsetSec int, cpuVal float64) []AlertNotification {
		now := t0.Add(time.Duration(offsetSec) * time.Second)
		ts := t0.Add(time.Duration(sampleOffsetSec) * time.Second).UnixMilli()
		v := cpuVal
		return e.srv.AlertEngine().IngestSnapshot(alice.User.ID, proto.HostSnapshot{
			SchemaVersion: 1,
			HostID:        hostID,
			Name:          "Prod-API-1",
			Status:        proto.SnapshotStatusConnected,
			SampledAt:     &ts,
			CPUPercent:    &v,
		}, now)
	}

	// 1. Streak broken after 2 high samples -> no alert
	if got := feedCPU(10, 10, 85); len(got) != 0 {
		t.Fatalf("expected 0 alerts on sample 1, got %+v", got)
	}
	if got := feedCPU(25, 25, 88); len(got) != 0 {
		t.Fatalf("expected 0 alerts on sample 2, got %+v", got)
	}
	if got := feedCPU(40, 40, 79); len(got) != 0 {
		t.Fatalf("expected streak reset at 79%%, got %+v", got)
	}

	// 2. Future clock-skewed sample (+20s in the future) must be rejected and NOT block valid samples!
	if got := feedCPU(50, 70, 95); len(got) != 0 {
		t.Fatalf("expected future sample rejected, got %+v", got)
	}

	// 3. 3 consecutive samples >= 80% at 15s idle cadence -> triggers exactly 1 alert on 3rd sample!
	if got := feedCPU(55, 55, 82); len(got) != 0 {
		t.Fatalf("expected 0 alerts on streak 1/3, got %+v", got)
	}
	// Duplicate timestamp must not extend streak
	if got := feedCPU(56, 55, 90); len(got) != 0 {
		t.Fatalf("duplicate sampledAt must not extend streak")
	}
	if got := feedCPU(70, 70, 84); len(got) != 0 {
		t.Fatalf("expected 0 alerts on streak 2/3, got %+v", got)
	}
	gotTrig := feedCPU(85, 85, 91.4)
	if len(gotTrig) != 1 || gotTrig[0].Kind != AlertKindTriggered || gotTrig[0].Metric != AlertMetricCPU {
		t.Fatalf("expected CPU triggered alert on 3rd sample, got %+v", gotTrig)
	}

	// 4. Hysteresis band: 76% (> recoveryThreshold 75%, < threshold 80%) must NOT recover!
	for i := 1; i <= 4; i++ {
		sec := 85 + i*15
		if got := feedCPU(sec, sec, 76.0); len(got) != 0 {
			t.Fatalf("hysteresis band 76%% must not recover: %+v", got)
		}
	}

	// 5. Recovery: 3 consecutive samples <= 75% emits recovered!
	_ = feedCPU(160, 160, 74.0)
	_ = feedCPU(175, 175, 72.0)
	gotRec := feedCPU(190, 190, 68.5)
	if len(gotRec) != 1 || gotRec[0].Kind != AlertKindRecovered {
		t.Fatalf("expected CPU recovered alert, got %+v", gotRec)
	}

	// 6. Cooldown enforcement: re-spiking at t+220..250s (< 85 + 300 = 385s) must NOT re-trigger!
	_ = feedCPU(205, 205, 92.0)
	_ = feedCPU(220, 220, 93.0)
	if got := feedCPU(235, 235, 94.0); len(got) != 0 {
		t.Fatalf("expected cooldown to suppress re-trigger before 385s, got %+v", got)
	}
	// Once cooldown has elapsed (t >= 385s), 3 consecutive samples >= 80% triggers again!
	_ = feedCPU(390, 390, 95.0)
	_ = feedCPU(405, 405, 95.5)
	gotAfterCooldown := feedCPU(420, 420, 96.0)
	if len(gotAfterCooldown) != 1 || gotAfterCooldown[0].Kind != AlertKindTriggered {
		t.Fatalf("expected trigger after 300s cooldown elapsed, got %+v", gotAfterCooldown)
	}

	// 7. Node Offline (> 30s) and Recovery (>= 15s) state machine!
	nodeID := "edge-gateway-node"
	expectedNodeHostUUID := NodeHostUUID(nodeID)
	n0 := t0.Add(1000 * time.Second)

	e.srv.AlertEngine().OnNodeConnected(alice.User.ID, nodeID, "Tokyo Edge", n0)
	e.srv.AlertEngine().OnNodeDisconnected(alice.User.ID, nodeID, "Tokyo Edge", n0.Add(10*time.Second))

	// Short 20s disconnect (< 30s) followed by reconnect -> zero alerts!
	if off := e.srv.AlertEngine().EvaluateOfflineStates(n0.Add(30 * time.Second)); len(off) != 0 {
		t.Fatalf("expected no offline alert at exact 20s elapsed, got %+v", off)
	}
	e.srv.AlertEngine().OnNodeConnected(alice.User.ID, nodeID, "Tokyo Edge", n0.Add(31*time.Second))
	if off := e.srv.AlertEngine().EvaluateOfflineStates(n0.Add(50 * time.Second)); len(off) != 0 {
		t.Fatalf("expected no alert after short flap reconnect, got %+v", off)
	}

	// Real outage: disconnect at +60s, check at +85s (25s <= 30s -> none) and +91s (31s > 30s -> triggered!)
	e.srv.AlertEngine().OnNodeDisconnected(alice.User.ID, nodeID, "Tokyo Edge", n0.Add(60*time.Second))
	if off := e.srv.AlertEngine().EvaluateOfflineStates(n0.Add(85 * time.Second)); len(off) != 0 {
		t.Fatalf("expected no offline alert at 25s, got %+v", off)
	}
	offTrig := e.srv.AlertEngine().EvaluateOfflineStates(n0.Add(91 * time.Second))
	if len(offTrig) != 1 || offTrig[0].Metric != AlertMetricOffline || offTrig[0].Kind != AlertKindTriggered || offTrig[0].HostID != expectedNodeHostUUID {
		t.Fatalf("expected offline triggered alert for %s, got %+v", expectedNodeHostUUID, offTrig)
	}

	// Node reconnects at +100s: at +110s (10s < 15s) not yet recovered; at +115s (15s >= 15s) recovered!
	e.srv.AlertEngine().OnNodeConnected(alice.User.ID, nodeID, "Tokyo Edge", n0.Add(100*time.Second))
	if off := e.srv.AlertEngine().EvaluateOfflineStates(n0.Add(110 * time.Second)); len(off) != 0 {
		t.Fatalf("expected offline recovery to wait >= 15s, got early %+v", off)
	}
	offRec := e.srv.AlertEngine().EvaluateOfflineStates(n0.Add(115 * time.Second))
	if len(offRec) != 1 || offRec[0].Metric != AlertMetricOffline || offRec[0].Kind != AlertKindRecovered {
		t.Fatalf("expected offline recovered alert at +15s online, got %+v", offRec)
	}

	// Wait for async worker queue to deliver all 5 events to capNotifier
	for i := 0; i < 5; i++ {
		select {
		case <-capNotifier.ch:
		case <-time.After(2 * time.Second):
			t.Fatalf("timed out waiting for async notifier event %d/5", i+1)
		}
	}

	// Verify GET /api/v1/alerts/events returns persisted history in DB
	var eventsResp struct {
		Events []proto.AlertEventInfo `json:"events"`
	}
	if code := e.doJSON(http.MethodGet, "/api/v1/alerts/events?limit=20", alice.AccessToken, nil, &eventsResp); code != http.StatusOK {
		t.Fatalf("GET /api/v1/alerts/events failed: %d", code)
	}
	if len(eventsResp.Events) != 5 {
		t.Fatalf("expected 5 persisted alert events in DB, got %d", len(eventsResp.Events))
	}
}

func generateTestP8KeyPEM(t *testing.T) (*ecdsa.PrivateKey, string) {
	t.Helper()
	priv, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	der, err := x509.MarshalPKCS8PrivateKey(priv)
	if err != nil {
		t.Fatal(err)
	}
	pemBytes := pem.EncodeToMemory(&pem.Block{
		Type:  "PRIVATE KEY",
		Bytes: der,
	})
	return priv, string(pemBytes)
}

func startMockHTTP2APNsServer(t *testing.T, handler http.HandlerFunc) (string, *http.Client) {
	t.Helper()
	tlsPriv, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	tmpl := &x509.Certificate{
		SerialNumber: big.NewInt(1),
		Subject:      pkix.Name{CommonName: "api.push.apple.com"},
		DNSNames:     []string{"api.push.apple.com", "api.sandbox.push.apple.com"},
		NotBefore:    time.Now().Add(-time.Hour),
		NotAfter:     time.Now().Add(24 * time.Hour),
		KeyUsage:     x509.KeyUsageDigitalSignature,
		ExtKeyUsage:  []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
	}
	certDER, err := x509.CreateCertificate(rand.Reader, tmpl, tmpl, &tlsPriv.PublicKey, tlsPriv)
	if err != nil {
		t.Fatal(err)
	}
	serverCert := tls.Certificate{
		Certificate: [][]byte{certDER},
		PrivateKey:  tlsPriv,
	}
	parsedCert, _ := x509.ParseCertificate(certDER)
	rootPool := x509.NewCertPool()
	rootPool.AddCert(parsedCert)

	rawPipe := newPipeListener()
	tlsLn := tls.NewListener(rawPipe, &tls.Config{
		Certificates: []tls.Certificate{serverCert},
		NextProtos:   []string{"h2", "http/1.1"},
		MinVersion:   tls.VersionTLS12,
	})

	h2Srv := &http.Server{
		Handler: handler,
		TLSConfig: &tls.Config{
			Certificates: []tls.Certificate{serverCert},
			NextProtos:   []string{"h2", "http/1.1"},
		},
	}
	go func() {
		_ = h2Srv.Serve(tlsLn)
	}()

	t.Cleanup(func() {
		_ = h2Srv.Close()
		_ = tlsLn.Close()
		_ = rawPipe.Close()
	})

	tr := &http.Transport{
		DialContext:       rawPipe.DialContext,
		ForceAttemptHTTP2: true,
		TLSClientConfig: &tls.Config{
			RootCAs:    rootPool,
			ServerName: "api.push.apple.com",
			NextProtos: []string{"h2", "http/1.1"},
			MinVersion: tls.VersionTLS12,
		},
	}
	return "https://api.push.apple.com", &http.Client{Transport: tr, Timeout: 5 * time.Second}
}

func TestOfficialAPNsHTTP2ES256SigningMaskingAnd410Cleanup(t *testing.T) {
	e := newTestEnv(t)
	// First registered user is admin!
	admin := registerTestUser(t, e, "rootadmin", "AdminPass123!")

	p8Priv, p8PEM := generateTestP8KeyPEM(t)

	// Configure Official APNs via PUT /api/v1/admin/settings
	var savedSettings proto.ServerSettings
	if code := e.doJSON(http.MethodPut, "/api/v1/admin/settings", admin.AccessToken, proto.ServerSettings{
		AllowOpenRegistration: true,
		DefaultMaxNodes:       20,
		DefaultRelayKbpsCap:   4096,
		PublicServerURL:       "https://mesh.example.com",
		STUNPort1:             3478,
		STUNPort2:             3479,
		APNsEnabled:           true,
		APNsTeamID:            "TEAM987654",
		APNsKeyID:             "KEY1234567",
		APNsBundleID:          "com.sshmon.ios",
		APNsEnvironment:       "production",
		APNsPrivateKey:        p8PEM,
	}, &savedSettings); code != http.StatusOK {
		t.Fatalf("PUT /api/v1/admin/settings failed: %d", code)
	}
	if !savedSettings.APNsKeyConfigured || savedSettings.APNsPrivateKey != "" {
		t.Fatalf("expected apnsKeyConfigured=true and apnsPrivateKey masked on PUT response, got %+v", savedSettings)
	}

	// Verify GET /api/v1/admin/settings masks .p8 private key completely!
	req, _ := http.NewRequest(http.MethodGet, e.baseURL+"/api/v1/admin/settings", nil)
	req.Header.Set("Authorization", "Bearer "+admin.AccessToken)
	getResp, err := e.httpCli.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	getBytes, _ := io.ReadAll(getResp.Body)
	_ = getResp.Body.Close()
	if strings.Contains(string(getBytes), "BEGIN PRIVATE KEY") || strings.Contains(string(getBytes), "apnsPrivateKey") {
		t.Fatalf("SECURITY VIOLATION: GET /api/v1/admin/settings leaked private key: %s", string(getBytes))
	}

	type capturedAPNsReq struct {
		ProtoMajor int
		Path       string
		AuthHeader string
		PushType   string
		Priority   string
		Topic      string
		Payload    APNsPushPayload
	}
	var mu sync.Mutex
	var received []capturedAPNsReq
	pushCh := make(chan capturedAPNsReq, 8)

	activeToken := strings.Repeat("ab", 32)
	stale410Token := strings.Repeat("cd", 32)

	apnsURL, apnsClient := startMockHTTP2APNsServer(t, func(w http.ResponseWriter, r *http.Request) {
		body, _ := io.ReadAll(r.Body)
		_ = r.Body.Close()
		var pl APNsPushPayload
		_ = json.Unmarshal(body, &pl)

		rec := capturedAPNsReq{
			ProtoMajor: r.ProtoMajor,
			Path:       r.URL.Path,
			AuthHeader: r.Header.Get("authorization"),
			PushType:   r.Header.Get("apns-push-type"),
			Priority:   r.Header.Get("apns-priority"),
			Topic:      r.Header.Get("apns-topic"),
			Payload:    pl,
		}
		mu.Lock()
		received = append(received, rec)
		mu.Unlock()
		pushCh <- rec

		if strings.HasSuffix(r.URL.Path, "/"+stale410Token) {
			w.WriteHeader(http.StatusGone)
			_, _ = w.Write([]byte(`{"reason":"Unregistered"}`))
			return
		}
		w.WriteHeader(http.StatusOK)
	})

	fakeNow := time.Date(2026, 11, 18, 18, 0, 0, 0, time.UTC)
	var clockMu sync.Mutex
	e.srv.APNsNotifier().SetClockForTest(func() time.Time {
		clockMu.Lock()
		defer clockMu.Unlock()
		return fakeNow
	})
	e.srv.APNsNotifier().SetEndpointOverrides(apnsURL, apnsURL, apnsClient)

	// Register both activeToken and stale410Token
	for _, dt := range []string{activeToken, stale410Token} {
		if code := e.doJSON(http.MethodPost, "/api/v1/devices/push-token", admin.AccessToken, proto.PushTokenRegisterRequest{
			DeviceToken: dt,
			BundleID:    "com.sshmon.ios",
			Platform:    "ios",
			Environment: "production",
			DeviceName:  "Admin iPhone 16 Pro",
		}, nil); code != http.StatusOK {
			t.Fatalf("register push token failed: %d", code)
		}
	}

	targetHostID := uuid.NewString()
	ev1 := AlertNotification{
		ID:        uuid.NewString(),
		HostID:    targetHostID,
		HostName:  "Core-DB-Primary",
		Metric:    AlertMetricCPU,
		Kind:      AlertKindTriggered,
		Value:     96.4,
		Threshold: 90,
		Title:     "Core-DB-Primary · CPU负载过高",
		Body:      "CPU持续达到 96.4%（告警阈值 90%）",
		SampledAt: fakeNow,
		CreatedAt: fakeNow,
	}

	if err := e.srv.APNsNotifier().Notify(context.Background(), admin.User.ID, ev1); err != nil {
		t.Fatalf("APNsNotifier.Notify failed: %v", err)
	}

	for i := 0; i < 2; i++ {
		select {
		case <-pushCh:
		case <-time.After(2 * time.Second):
			t.Fatal("timed out waiting for mock APNs HTTP/2 requests")
		}
	}

	mu.Lock()
	firstBatch := append([]capturedAPNsReq(nil), received...)
	mu.Unlock()
	if len(firstBatch) != 2 {
		t.Fatalf("expected 2 APNs requests (active + 410 token), got %d", len(firstBatch))
	}

	req0 := firstBatch[0]
	if req0.ProtoMajor != 2 {
		t.Fatalf("expected HTTP/2 (ProtoMajor=2), got ProtoMajor=%d", req0.ProtoMajor)
	}
	if req0.PushType != "alert" || req0.Priority != "10" || req0.Topic != "com.sshmon.ios" {
		t.Fatalf("unexpected APNs headers: %+v", req0)
	}
	if req0.Payload.APS.Sound != "default" || req0.Payload.APS.InterruptionLevel != "time-sensitive" {
		t.Fatalf("unexpected APS payload: %+v", req0.Payload.APS)
	}
	if req0.Payload.HostID != targetHostID || req0.Payload.HostName != "Core-DB-Primary" || req0.Payload.Metric != "cpu" || req0.Payload.Kind != "triggered" {
		t.Fatalf("unexpected custom APNs deep-link fields: %+v", req0.Payload)
	}

	// Verify ES256 JWT cryptographic signature, kid header, and iss/iat claims!
	jwtStr1 := strings.TrimSpace(strings.TrimPrefix(req0.AuthHeader, "bearer "))
	parsedTok, err := jwt.Parse(jwtStr1, func(tok *jwt.Token) (any, error) {
		if tok.Header["alg"] != "ES256" || tok.Header["kid"] != "KEY1234567" {
			t.Fatalf("unexpected APNs JWT header: %+v", tok.Header)
		}
		return &p8Priv.PublicKey, nil
	})
	if err != nil || !parsedTok.Valid {
		t.Fatalf("invalid ES256 APNs JWT signature: %v", err)
	}
	claims := parsedTok.Claims.(jwt.MapClaims)
	if claims["iss"] != "TEAM987654" {
		t.Fatalf("expected iss=TEAM987654, got %v", claims["iss"])
	}

	// Verify 410 Unregistered token was automatically purged from DB!
	var remainingTokens []PushDeviceTokenModel
	_ = e.srv.db.Where("user_id = ?", admin.User.ID).Find(&remainingTokens).Error
	if len(remainingTokens) != 1 || remainingTokens[0].DeviceToken != activeToken {
		t.Fatalf("expected 410 token auto-cleaned leaving only activeToken, got %+v", remainingTokens)
	}

	// Advance clock by 20 minutes (< 50m TTL) -> must reuse cached JWT!
	clockMu.Lock()
	fakeNow = fakeNow.Add(20 * time.Minute)
	clockMu.Unlock()
	if err := e.srv.APNsNotifier().Notify(context.Background(), admin.User.ID, ev1); err != nil {
		t.Fatal(err)
	}
	reqCached := <-pushCh
	jwtStrCached := strings.TrimSpace(strings.TrimPrefix(reqCached.AuthHeader, "bearer "))
	if jwtStrCached != jwtStr1 {
		t.Fatal("expected APNs ES256 JWT to be cached within 50-minute window")
	}

	// Advance clock past 50 minutes (+31m -> total +51m) -> must mint fresh JWT!
	clockMu.Lock()
	fakeNow = fakeNow.Add(31 * time.Minute)
	clockMu.Unlock()
	if err := e.srv.APNsNotifier().Notify(context.Background(), admin.User.ID, ev1); err != nil {
		t.Fatal(err)
	}
	reqRotated := <-pushCh
	jwtStrRotated := strings.TrimSpace(strings.TrimPrefix(reqRotated.AuthHeader, "bearer "))
	if jwtStrRotated == jwtStr1 {
		t.Fatal("expected APNs ES256 JWT to refresh after 50 minutes")
	}
}

func TestPureClientNodeFilteringAndSnapshotNameEmojiBidiSanitization(t *testing.T) {
	e := newTestEnv(t)
	alice := registerTestUser(t, e, "iosviewer", "Password123!")
	bob := registerTestUser(t, e, "sharepeer", "Password123!")

	// 1. Register an iPhone pure-client netd node (AllowHostMetrics=false) and connect /ws/signal.
	iphoneNodeID := uuid.NewString()
	var iphoneNode proto.NodeInfo
	if code := e.doJSON(http.MethodPost, "/api/v1/nodes/register", alice.AccessToken, proto.RegisterNodeRequest{
		NodeID:    iphoneNodeID,
		Name:      "Alice iPhone 16 Pro",
		Hostname:  "iphone.local",
		OSType:    "ios",
		PublicKey: genNodePubKeyB64(t),
		Policy:    proto.NodeSelfPolicy{AllowHostMetrics: false},
	}, &iphoneNode); code != http.StatusOK {
		t.Fatalf("register iPhone client node failed: %d", code)
	}
	iphoneWS := dialTestSignal(t, e, alice.AccessToken, iphoneNodeID)
	_ = iphoneWS.waitType(t, "peers_snapshot", 2*time.Second)

	// Even if a pure-client node sends a stray "metrics" frame, server ignores it and must not synthesize a host.
	strayCPU := 19.0
	if err := iphoneWS.conn.WriteJSON(proto.SignalEnvelope{
		Type:    "metrics",
		Metrics: &proto.NodeMetricsPayload{CPUPercent: &strayCPU},
	}); err != nil {
		t.Fatalf("write stray metrics: %v", err)
	}

	// 2. Register a shared node from Bob with AllowHostMetrics=false (e.g. connector-only share).
	var bobConnectorNode proto.NodeInfo
	if code := e.doJSON(http.MethodPost, "/api/v1/nodes/register", bob.AccessToken, proto.RegisterNodeRequest{
		NodeID:    "bob-connector-only",
		Name:      "Bob Connector Gateway",
		OSType:    "linux",
		PublicKey: genNodePubKeyB64(t),
		Policy:    proto.NodeSelfPolicy{AllowHostMetrics: true, ActAsConnector: true},
	}, &bobConnectorNode); code != http.StatusOK {
		t.Fatalf("register bob connector node failed: %d", code)
	}
	var noMetricsShare proto.ShareCodeInfo
	if code := e.doJSON(http.MethodPost, "/api/v1/shares", bob.AccessToken, proto.CreateShareRequest{
		NodeID:           bobConnectorNode.ID,
		AllowHostMetrics: false,
		SubnetPolicy:     proto.SubnetPolicy{Mode: proto.SubnetCustomList, AllowedRules: []string{"10.0.0.5:22"}},
	}, &noMetricsShare); code != http.StatusOK {
		t.Fatalf("create connector-only share failed: %d", code)
	}
	if code := e.doJSON(http.MethodPost, "/api/v1/shares/redeem", alice.AccessToken, proto.RedeemShareRequest{
		Code: noMetricsShare.Code,
	}, nil); code != http.StatusOK {
		t.Fatalf("redeem connector-only share failed: %d", code)
	}

	// 3. Register an owned monitored Mac node (AllowHostMetrics=true) with compound ZWJ Emoji + Bidi/control pollution.
	macNodeID := uuid.NewString()
	dirtyMacName := "\uFEFF👨\u200D💻\u202E mac-studio-01\u2066 🖥️\u2028\x07"
	wantMacName := "👨‍💻 mac-studio-01 🖥️"
	var macNode proto.NodeInfo
	if code := e.doJSON(http.MethodPost, "/api/v1/nodes/register", alice.AccessToken, proto.RegisterNodeRequest{
		NodeID:    macNodeID,
		Name:      dirtyMacName,
		OSType:    "darwin",
		PublicKey: genNodePubKeyB64(t),
		Policy:    proto.NodeSelfPolicy{AllowHostMetrics: true},
	}, &macNode); code != http.StatusOK {
		t.Fatalf("register mac node failed: %d", code)
	}
	macWS := dialTestSignal(t, e, alice.AccessToken, macNodeID)
	_ = macWS.waitType(t, "peers_snapshot", 2*time.Second)

	// 4. Report a pure SSH host whose name also contains ZWJ flag Emoji + Bidi/line-separator characters.
	sshHostID := uuid.NewString()
	dirtySSHName := " \u202A👨‍💻 hk-prod-01\u202C\u2029\u2069 🏳️‍🌈\x1b "
	wantSSHName := "👨‍💻 hk-prod-01 🏳️‍🌈"
	sampledTS := proto.EpochMillis(time.Now().Add(-2 * time.Second).UnixMilli())
	sshCPU := 36.4
	sshMem := 61.2
	sshDisk := 55.0
	var reportResp proto.SnapshotReportResponse
	if code := e.doJSON(http.MethodPost, "/api/v1/snapshots/report", alice.AccessToken, proto.SnapshotReportRequest{
		SourceNodeID: iphoneNodeID,
		Hosts: []proto.ScalarHostSnapshot{
			{
				HostID:        sshHostID,
				Name:          dirtySSHName,
				Status:        proto.SnapshotStatusConnected,
				SampledAt:     &sampledTS,
				CPUPercent:    &sshCPU,
				MemoryPercent: &sshMem,
				DiskPercent:   &sshDisk,
			},
		},
	}, &reportResp); code != http.StatusOK {
		t.Fatalf("report pure SSH host failed: %d", code)
	}

	// Poll GET /v1/snapshots and inspect raw JSON contract + filtered host list.
	req, _ := http.NewRequest(http.MethodGet, e.baseURL+"/v1/snapshots", nil)
	req.Header.Set("Authorization", "Bearer "+alice.AccessToken)
	resp, err := e.httpCli.Do(req)
	if err != nil {
		t.Fatalf("GET /v1/snapshots failed: %v", err)
	}
	rawBody, _ := io.ReadAll(resp.Body)
	_ = resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("expected 200 from GET /v1/snapshots, got %d: %s", resp.StatusCode, string(rawBody))
	}

	var catalog proto.WatchCatalog
	if err := json.Unmarshal(rawBody, &catalog); err != nil {
		t.Fatalf("unmarshal WatchCatalog: %v", err)
	}

	byID := make(map[string]proto.HostSnapshot, len(catalog.Hosts))
	for _, h := range catalog.Hosts {
		byID[h.HostID] = h
	}

	// Verify iPhone client node (AllowHostMetrics=false) and connector-only shared node are NOT synthesized!
	if leaked, exists := byID[NodeHostUUID(iphoneNodeID)]; exists {
		t.Fatalf("expected AllowHostMetrics=false iPhone client node to be excluded from WatchCatalog, got %+v", leaked)
	}
	if leaked, exists := byID[NodeHostUUID(bobConnectorNode.ID)]; exists {
		t.Fatalf("expected AllowHostMetrics=false shared node to be excluded from WatchCatalog, got %+v", leaked)
	}
	if len(catalog.Hosts) != 2 {
		t.Fatalf("expected exactly 2 monitored hosts (1 AllowHostMetrics Mac + 1 reported SSH), got %d: %s", len(catalog.Hosts), string(rawBody))
	}

	gotMac, ok := byID[NodeHostUUID(macNodeID)]
	if !ok {
		t.Fatalf("missing AllowHostMetrics=true Mac node in catalog: %+v", catalog.Hosts)
	}
	if gotMac.Name != wantMacName {
		t.Fatalf("expected sanitized Mac name %q, got %q", wantMacName, gotMac.Name)
	}

	gotSSH, ok := byID[sshHostID]
	if !ok {
		t.Fatalf("missing reported pure SSH host in catalog: %+v", catalog.Hosts)
	}
	if gotSSH.Name != wantSSHName {
		t.Fatalf("expected sanitized SSH name %q, got %q", wantSSHName, gotSSH.Name)
	}
	for _, h := range catalog.Hosts {
		for _, r := range h.Name {
			if isForbiddenSnapshotNameRune(r) {
				t.Fatalf("forbidden control/bidi rune U+%04X leaked in host name %q", r, h.Name)
			}
		}
	}

	// Send live metrics from Mac node, then disable AllowHostMetrics -> stale netd snapshot must also be hidden!
	liveCPU := 44.0
	if err := macWS.conn.WriteJSON(proto.SignalEnvelope{
		Type:    "metrics",
		Metrics: &proto.NodeMetricsPayload{CPUPercent: &liveCPU},
	}); err != nil {
		t.Fatalf("macWS write metrics: %v", err)
	}
	deadline := time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) {
		if _, _, ok := e.srv.SnapshotPool().getHostWithSource(alice.User.ID, NodeHostUUID(macNodeID)); ok {
			break
		}
		time.Sleep(15 * time.Millisecond)
	}

	if code := e.doJSON(http.MethodPut, "/api/v1/nodes/"+macNodeID+"/policy", alice.AccessToken, proto.NodeSelfPolicy{
		AllowHostMetrics: false,
	}, nil); code != http.StatusOK {
		t.Fatalf("disable Mac AllowHostMetrics failed: %d", code)
	}

	var afterDisable proto.WatchCatalog
	if code := e.doJSON(http.MethodGet, "/v1/snapshots", alice.AccessToken, nil, &afterDisable); code != http.StatusOK {
		t.Fatalf("GET /v1/snapshots after policy disable failed: %d", code)
	}
	if len(afterDisable.Hosts) != 1 || afterDisable.Hosts[0].HostID != sshHostID {
		t.Fatalf("expected only reported SSH host after disabling Mac AllowHostMetrics, got %+v", afterDisable.Hosts)
	}
}

func TestGetSnapshotsExcludesCallerSelfNodeWhileKeepingReportedSSHHosts(t *testing.T) {
	e := newTestEnv(t)
	alice := registerTestUser(t, e, "alice-self-filter", "Password123!")

	macAID := uuid.NewString()
	macBID := uuid.NewString()

	var macANode proto.NodeInfo
	if code := e.doJSON(http.MethodPost, "/api/v1/nodes/register", alice.AccessToken, proto.RegisterNodeRequest{
		NodeID:    macAID,
		Name:      "This Mac Studio",
		Hostname:  "mac-studio.local",
		OSType:    "darwin",
		PublicKey: "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=",
		Policy:    proto.NodeSelfPolicy{AllowHostMetrics: true},
	}, &macANode); code != http.StatusOK {
		t.Fatalf("register macA failed: %d", code)
	}

	var macBNode proto.NodeInfo
	if code := e.doJSON(http.MethodPost, "/api/v1/nodes/register", alice.AccessToken, proto.RegisterNodeRequest{
		NodeID:    macBID,
		Name:      "Remote Mac mini",
		Hostname:  "remote-mini.local",
		OSType:    "darwin",
		PublicKey: "BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB=",
		Policy:    proto.NodeSelfPolicy{AllowHostMetrics: true},
	}, &macBNode); code != http.StatusOK {
		t.Fatalf("register macB failed: %d", code)
	}

	wsA := dialTestSignal(t, e, alice.AccessToken, macAID)
	_ = wsA.waitType(t, "peers_snapshot", 2*time.Second)
	wsB := dialTestSignal(t, e, alice.AccessToken, macBID)
	_ = wsB.waitType(t, "peers_snapshot", 2*time.Second)

	cpuVal := 22.5
	if err := wsA.conn.WriteJSON(proto.SignalEnvelope{
		Type:    "metrics",
		Metrics: &proto.NodeMetricsPayload{CPUPercent: &cpuVal},
	}); err != nil {
		t.Fatalf("wsA write metrics: %v", err)
	}
	deadline := time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) {
		if _, _, ok := e.srv.SnapshotPool().getHostWithSource(alice.User.ID, NodeHostUUID(macAID)); ok {
			break
		}
		time.Sleep(15 * time.Millisecond)
	}

	reportedSSHID := uuid.NewString()
	ts := proto.EpochMillis(time.Now().UnixMilli())
	sshCPU := 41.0
	if code := e.doJSON(http.MethodPost, "/api/v1/snapshots/report", alice.AccessToken, proto.SnapshotReportRequest{
		SourceNodeID: macAID,
		Hosts: []proto.ScalarHostSnapshot{
			{
				HostID:     reportedSSHID,
				Name:       "Prod Linux",
				Status:     proto.SnapshotStatusConnected,
				SampledAt:  &ts,
				CPUPercent: &sshCPU,
			},
		},
	}, nil); code != http.StatusOK {
		t.Fatalf("report SSH snapshot failed: %d", code)
	}

	// 1. Default GET /v1/snapshots (mobile/watch viewers) preserves all 3 hosts for backward compatibility.
	var fullCatalog proto.WatchCatalog
	if code := e.doJSON(http.MethodGet, "/v1/snapshots", alice.AccessToken, nil, &fullCatalog); code != http.StatusOK {
		t.Fatalf("GET /v1/snapshots failed: %d", code)
	}
	if len(fullCatalog.Hosts) != 3 {
		t.Fatalf("expected 3 hosts without excludeNodeId, got %d: %+v", len(fullCatalog.Hosts), fullCatalog.Hosts)
	}

	// 2. Querying with ?excludeNodeId=<macAID> excludes caller's self netd node while keeping remote node + reported SSH host.
	var filteredCatalog proto.WatchCatalog
	if code := e.doJSON(http.MethodGet, "/v1/snapshots?excludeNodeId="+macAID, alice.AccessToken, nil, &filteredCatalog); code != http.StatusOK {
		t.Fatalf("GET /v1/snapshots?excludeNodeId failed: %d", code)
	}
	if len(filteredCatalog.Hosts) != 2 {
		t.Fatalf("expected 2 hosts with excludeNodeId, got %d: %+v", len(filteredCatalog.Hosts), filteredCatalog.Hosts)
	}
	for _, h := range filteredCatalog.Hosts {
		if h.HostID == NodeHostUUID(macAID) {
			t.Fatalf("caller self node %s leaked into filtered catalog: %+v", macAID, h)
		}
	}

	// 3. Header X-SSHMon-Node-ID also excludes caller self node.
	req, _ := http.NewRequest(http.MethodGet, e.baseURL+"/v1/snapshots", nil)
	req.Header.Set("Authorization", "Bearer "+alice.AccessToken)
	req.Header.Set("X-SSHMon-Node-ID", macAID)
	resp, err := e.httpCli.Do(req)
	if err != nil {
		t.Fatalf("GET /v1/snapshots with X-SSHMon-Node-ID failed: %v", err)
	}
	defer resp.Body.Close()
	var headerFiltered proto.WatchCatalog
	if err := json.NewDecoder(resp.Body).Decode(&headerFiltered); err != nil {
		t.Fatalf("decode headerFiltered catalog: %v", err)
	}
	if len(headerFiltered.Hosts) != 2 {
		t.Fatalf("expected 2 hosts via X-SSHMon-Node-ID header, got %d: %+v", len(headerFiltered.Hosts), headerFiltered.Hosts)
	}
}
