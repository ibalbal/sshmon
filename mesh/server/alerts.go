package server

import (
	"context"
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
	"time"

	"github.com/google/uuid"
	"gorm.io/gorm"

	"sshmon/mesh/proto"
)

const (
	AlertMetricCPU      = "cpu"
	AlertMetricMemory   = "memory"
	AlertMetricDisk     = "disk"
	AlertMetricOffline  = "offline"
	AlertMetricSecurity = "security"

	AlertKindTriggered = "triggered"
	AlertKindRecovered = "recovered"

	defaultAlertThreshold          = 90.0
	defaultAlertRecoveryDelta      = 5.0
	defaultAlertConsecutiveSamples = 3
	defaultAlertCooldownSeconds    = 300
	defaultAlertOfflineSeconds     = 30
	defaultAlertOfflineRecovSecs   = 15
	defaultMaxSampleAge            = 60 * time.Second

	alertNotifyQueueSize   = 256
	alertNotifyWorkers     = 4
	maxStoredEventsPerUser = 200
)

// AlertNotification is the normalized event passed to every registered AlertNotifier.
type AlertNotification struct {
	ID        string
	HostID    string
	HostName  string
	Metric    string // "cpu" | "memory" | "disk" | "offline"
	Kind      string // "triggered" | "recovered"
	Value     float64
	Threshold float64
	Title     string
	Body      string
	Message   string
	SampledAt time.Time
	CreatedAt time.Time
}

// AlertNotifier is the pluggable notification driver interface (APNs, Feishu, DingTalk, Email, Webhook, etc.).
type AlertNotifier interface {
	Name() string
	Notify(ctx context.Context, userID string, ev AlertNotification) error
}

type alertDispatchJob struct {
	userID string
	ev     AlertNotification
}

type metricEvalKey struct {
	userID string
	hostID string
	metric string
}

type metricEvalState struct {
	lastSample time.Time
	lastEvent  time.Time
	above      int
	below      int
	active     bool
}

type nodePresenceKey struct {
	userID string
	nodeID string
}

type nodePresenceState struct {
	userID          string
	nodeID          string
	hostID          string
	nodeName        string
	online          bool
	connectedAt     time.Time
	disconnectedAt  time.Time
	lastTriggeredAt time.Time
	alertActive     bool
}

// AlertEngine runs the 7x24 threshold hysteresis/streak/cooldown/recovery state machine
// and node offline detector, persists AlertEventModel rows on transitions, and dispatches
// notifications asynchronously through a bounded worker queue.
type AlertEngine struct {
	db *gorm.DB

	notifiersMu sync.RWMutex
	notifiers   []AlertNotifier

	mu          sync.Mutex
	rulesCache  map[string]proto.AlertRulesConfig
	metricState map[metricEvalKey]metricEvalState
	nodeStates  map[nodePresenceKey]*nodePresenceState

	queue     chan alertDispatchJob
	ctx       context.Context
	cancel    context.CancelFunc
	closeOnce sync.Once
	wg        sync.WaitGroup
}

func NewAlertEngine(db *gorm.DB, startTicker bool) *AlertEngine {
	ctx, cancel := context.WithCancel(context.Background())
	e := &AlertEngine{
		db:          db,
		rulesCache:  make(map[string]proto.AlertRulesConfig),
		metricState: make(map[metricEvalKey]metricEvalState),
		nodeStates:  make(map[nodePresenceKey]*nodePresenceState),
		queue:       make(chan alertDispatchJob, alertNotifyQueueSize),
		ctx:         ctx,
		cancel:      cancel,
	}

	for i := 0; i < alertNotifyWorkers; i++ {
		e.wg.Add(1)
		go func() {
			defer e.wg.Done()
			e.runWorker()
		}()
	}

	if startTicker {
		e.wg.Add(1)
		go func() {
			defer e.wg.Done()
			e.runOfflineTicker()
		}()
	}

	return e
}

func (e *AlertEngine) Close() {
	e.closeOnce.Do(func() {
		e.cancel()
		e.wg.Wait()
	})
}

func (e *AlertEngine) RegisterNotifier(n AlertNotifier) {
	if n == nil {
		return
	}
	e.notifiersMu.Lock()
	e.notifiers = append(e.notifiers, n)
	e.notifiersMu.Unlock()
}

func (e *AlertEngine) Notifiers() []AlertNotifier {
	e.notifiersMu.RLock()
	out := append([]AlertNotifier(nil), e.notifiers...)
	e.notifiersMu.RUnlock()
	return out
}

func DefaultAlertRulesConfig() proto.AlertRulesConfig {
	cfg := proto.AlertRulesConfig{
		Enabled:                true,
		CPUThreshold:           defaultAlertThreshold,
		MemoryThreshold:        defaultAlertThreshold,
		DiskThreshold:          defaultAlertThreshold,
		RecoveryDelta:          defaultAlertRecoveryDelta,
		ConsecutiveSamples:     defaultAlertConsecutiveSamples,
		CooldownSeconds:        defaultAlertCooldownSeconds,
		OfflineEnabled:         true,
		OfflineSeconds:         defaultAlertOfflineSeconds,
		OfflineRecoverySeconds: defaultAlertOfflineRecovSecs,
	}
	cfg.Rules = buildRuleItemsFromConfig(cfg)
	return cfg
}

func buildRuleItemsFromConfig(cfg proto.AlertRulesConfig) []proto.AlertRuleItem {
	delta := cfg.RecoveryDelta
	if delta <= 0 || math.IsNaN(delta) || math.IsInf(delta, 0) {
		delta = defaultAlertRecoveryDelta
	}
	mk := func(metric string, th float64) proto.AlertRuleItem {
		rec := math.Max(0, th-delta)
		return proto.AlertRuleItem{
			Metric:             metric,
			Enabled:            cfg.Enabled,
			Threshold:          th,
			RecoveryThreshold:  rec,
			ConsecutiveSamples: cfg.ConsecutiveSamples,
			CooldownSeconds:    cfg.CooldownSeconds,
		}
	}
	return []proto.AlertRuleItem{
		mk(AlertMetricCPU, cfg.CPUThreshold),
		mk(AlertMetricMemory, cfg.MemoryThreshold),
		mk(AlertMetricDisk, cfg.DiskThreshold),
	}
}

func normalizeAlertRulesConfig(cfg proto.AlertRulesConfig) proto.AlertRulesConfig {
	if math.IsNaN(cfg.CPUThreshold) || math.IsInf(cfg.CPUThreshold, 0) || cfg.CPUThreshold <= 0 || cfg.CPUThreshold > 100 {
		cfg.CPUThreshold = defaultAlertThreshold
	}
	if math.IsNaN(cfg.MemoryThreshold) || math.IsInf(cfg.MemoryThreshold, 0) || cfg.MemoryThreshold <= 0 || cfg.MemoryThreshold > 100 {
		cfg.MemoryThreshold = defaultAlertThreshold
	}
	if math.IsNaN(cfg.DiskThreshold) || math.IsInf(cfg.DiskThreshold, 0) || cfg.DiskThreshold <= 0 || cfg.DiskThreshold > 100 {
		cfg.DiskThreshold = defaultAlertThreshold
	}
	if math.IsNaN(cfg.RecoveryDelta) || math.IsInf(cfg.RecoveryDelta, 0) || cfg.RecoveryDelta < 0 || cfg.RecoveryDelta > 50 {
		cfg.RecoveryDelta = defaultAlertRecoveryDelta
	}
	if cfg.ConsecutiveSamples < 1 || cfg.ConsecutiveSamples > 10000 {
		cfg.ConsecutiveSamples = defaultAlertConsecutiveSamples
	}
	if cfg.CooldownSeconds < 0 || cfg.CooldownSeconds > 86400*7 {
		cfg.CooldownSeconds = defaultAlertCooldownSeconds
	}
	if cfg.OfflineSeconds < 1 || cfg.OfflineSeconds > 86400 {
		cfg.OfflineSeconds = defaultAlertOfflineSeconds
	}
	if cfg.OfflineRecoverySeconds < 1 || cfg.OfflineRecoverySeconds > 3600 {
		cfg.OfflineRecoverySeconds = defaultAlertOfflineRecovSecs
	}

	// Preserve per-rule overrides if provided and valid; otherwise build from top-level fields.
	if len(cfg.Rules) > 0 {
		byMetric := make(map[string]proto.AlertRuleItem, len(cfg.Rules))
		for _, r := range cfg.Rules {
			m := strings.ToLower(strings.TrimSpace(r.Metric))
			if m != AlertMetricCPU && m != AlertMetricMemory && m != AlertMetricDisk {
				continue
			}
			if math.IsNaN(r.Threshold) || math.IsInf(r.Threshold, 0) || r.Threshold < 0 || r.Threshold > 100 {
				continue
			}
			rec := r.RecoveryThreshold
			if math.IsNaN(rec) || math.IsInf(rec, 0) || rec < 0 || rec > r.Threshold {
				rec = math.Max(0, r.Threshold-cfg.RecoveryDelta)
			}
			cs := r.ConsecutiveSamples
			if cs < 1 || cs > 10000 {
				cs = cfg.ConsecutiveSamples
			}
			cd := r.CooldownSeconds
			if cd < 0 || cd > 86400*7 {
				cd = cfg.CooldownSeconds
			}
			r.Metric = m
			r.RecoveryThreshold = rec
			r.ConsecutiveSamples = cs
			r.CooldownSeconds = cd
			byMetric[m] = r

			switch m {
			case AlertMetricCPU:
				cfg.CPUThreshold = r.Threshold
			case AlertMetricMemory:
				cfg.MemoryThreshold = r.Threshold
			case AlertMetricDisk:
				cfg.DiskThreshold = r.Threshold
			}
		}
		defaults := buildRuleItemsFromConfig(cfg)
		merged := make([]proto.AlertRuleItem, 0, 3)
		for _, d := range defaults {
			if custom, ok := byMetric[d.Metric]; ok {
				merged = append(merged, custom)
			} else {
				merged = append(merged, d)
			}
		}
		cfg.Rules = merged
	} else {
		cfg.Rules = buildRuleItemsFromConfig(cfg)
	}
	return cfg
}

func (e *AlertEngine) GetRulesConfig(userID string) proto.AlertRulesConfig {
	e.mu.Lock()
	cached, ok := e.rulesCache[userID]
	e.mu.Unlock()
	if ok {
		return cloneRulesConfig(cached)
	}

	cfg := DefaultAlertRulesConfig()
	if e.db != nil && userID != "" {
		var rec AlertRuleConfigModel
		if err := e.db.First(&rec, "user_id = ?", userID).Error; err == nil && rec.ConfigJSON != "" {
			var stored proto.AlertRulesConfig
			if json.Unmarshal([]byte(rec.ConfigJSON), &stored) == nil {
				cfg = normalizeAlertRulesConfig(stored)
			}
		}
	}

	e.mu.Lock()
	e.rulesCache[userID] = cfg
	e.mu.Unlock()
	return cloneRulesConfig(cfg)
}

func (e *AlertEngine) SaveRulesConfig(userID string, cfg proto.AlertRulesConfig) (proto.AlertRulesConfig, error) {
	norm := normalizeAlertRulesConfig(cfg)
	raw, err := json.Marshal(norm)
	if err != nil {
		return norm, err
	}
	if e.db != nil {
		rec := AlertRuleConfigModel{
			UserID:     userID,
			ConfigJSON: string(raw),
			UpdatedAt:  time.Now().UTC(),
		}
		if err := e.db.Save(&rec).Error; err != nil {
			return norm, err
		}
	}
	e.mu.Lock()
	e.rulesCache[userID] = norm
	e.mu.Unlock()
	return cloneRulesConfig(norm), nil
}

func cloneRulesConfig(cfg proto.AlertRulesConfig) proto.AlertRulesConfig {
	out := cfg
	if len(cfg.Rules) > 0 {
		out.Rules = append([]proto.AlertRuleItem(nil), cfg.Rules...)
	}
	return out
}

// IngestSnapshot evaluates CPU, Memory, and Disk rules against a fresh HostSnapshot using the
// exact hysteresis/streak/cooldown/recovery state machine from Sources/SSHMonShared/AlertEvaluator.swift.
func (e *AlertEngine) IngestSnapshot(userID string, snap proto.HostSnapshot, now time.Time) []AlertNotification {
	if userID == "" || snap.HostID == "" {
		return nil
	}
	cfg := e.GetRulesConfig(userID)
	if !cfg.Enabled {
		return nil
	}

	var sampledAt time.Time
	if snap.SampledAt != nil && *snap.SampledAt > 0 {
		sampledAt = time.UnixMilli(*snap.SampledAt).UTC()
	} else {
		sampledAt = now.UTC()
	}

	var emitted []AlertNotification

	e.mu.Lock()
	for _, rule := range cfg.Rules {
		if !rule.Enabled {
			continue
		}
		key := metricEvalKey{
			userID: userID,
			hostID: snap.HostID,
			metric: rule.Metric,
		}
		state := e.metricState[key]

		age := now.Sub(sampledAt)
		if age < -5*time.Second {
			// Rejected future input must not move lastSample forward.
			state.above = 0
			state.below = 0
			e.metricState[key] = state
			continue
		}
		// Duplicate and late samples never extend a streak or repeat events.
		if !state.lastSample.IsZero() && !sampledAt.After(state.lastSample) {
			continue
		}

		continuous := state.lastSample.IsZero() || sampledAt.Sub(state.lastSample) <= defaultMaxSampleAge
		if !continuous {
			state.above = 0
			state.below = 0
		}
		state.lastSample = sampledAt

		var valPtr *float64
		if snap.Status == proto.SnapshotStatusConnected {
			switch rule.Metric {
			case AlertMetricCPU:
				valPtr = snap.CPUPercent
			case AlertMetricMemory:
				valPtr = snap.MemoryPercent
			case AlertMetricDisk:
				valPtr = snap.DiskPercent
			}
		}

		if age > defaultMaxSampleAge || valPtr == nil || math.IsNaN(*valPtr) || math.IsInf(*valPtr, 0) {
			state.above = 0
			state.below = 0
			e.metricState[key] = state
			continue
		}

		val := *valPtr
		cooldownDur := time.Duration(rule.CooldownSeconds) * time.Second

		if !state.active {
			if val >= rule.Threshold {
				state.above++
				if state.above > rule.ConsecutiveSamples {
					state.above = rule.ConsecutiveSamples
				}
			} else {
				state.above = 0
			}
			if state.above >= rule.ConsecutiveSamples {
				cooled := state.lastEvent.IsZero() || now.Sub(state.lastEvent) >= cooldownDur
				if cooled {
					ev := buildMetricNotification(snap.HostID, snap.Name, rule.Metric, AlertKindTriggered, val, rule.Threshold, sampledAt, now)
					emitted = append(emitted, ev)
					state.lastEvent = now
					state.active = true
					state.above = 0
				}
			}
		} else {
			if val <= rule.RecoveryThreshold {
				state.below++
				if state.below > rule.ConsecutiveSamples {
					state.below = rule.ConsecutiveSamples
				}
			} else {
				state.below = 0
			}
			if state.below >= rule.ConsecutiveSamples {
				ev := buildMetricNotification(snap.HostID, snap.Name, rule.Metric, AlertKindRecovered, val, rule.RecoveryThreshold, sampledAt, now)
				emitted = append(emitted, ev)
				state.active = false
				state.below = 0
				state.above = 0
			}
		}

		e.metricState[key] = state
	}
	e.mu.Unlock()

	for _, ev := range emitted {
		e.persistAndEnqueue(userID, ev)
	}
	return emitted
}

// OnNodeConnected records that a netd node connected to /ws/signal at now.
func (e *AlertEngine) OnNodeConnected(userID, nodeID, nodeName string, now time.Time) {
	if userID == "" || nodeID == "" {
		return
	}
	e.mu.Lock()
	key := nodePresenceKey{userID: userID, nodeID: nodeID}
	st, ok := e.nodeStates[key]
	if !ok {
		st = &nodePresenceState{
			userID: userID,
			nodeID: nodeID,
			hostID: NodeHostUUID(nodeID),
		}
		e.nodeStates[key] = st
	}
	if clean := sanitizeSnapshotName(nodeName); clean != "" {
		st.nodeName = clean
	} else if st.nodeName == "" {
		st.nodeName = "Mesh Node"
	}
	st.online = true
	st.connectedAt = now
	st.disconnectedAt = time.Time{}
	e.mu.Unlock()
}

// OnNodeDisconnected records that a netd node disconnected from /ws/signal at now.
func (e *AlertEngine) OnNodeDisconnected(userID, nodeID, nodeName string, now time.Time) {
	if userID == "" || nodeID == "" {
		return
	}
	e.mu.Lock()
	key := nodePresenceKey{userID: userID, nodeID: nodeID}
	st, ok := e.nodeStates[key]
	if !ok {
		st = &nodePresenceState{
			userID: userID,
			nodeID: nodeID,
			hostID: NodeHostUUID(nodeID),
		}
		e.nodeStates[key] = st
	}
	if clean := sanitizeSnapshotName(nodeName); clean != "" {
		st.nodeName = clean
	} else if st.nodeName == "" {
		st.nodeName = "Mesh Node"
	}
	st.online = false
	st.disconnectedAt = now
	st.connectedAt = time.Time{}

	// Also reset metric streaks for this disconnected node host while keeping active/lastEvent intact.
	for mk, ms := range e.metricState {
		if mk.userID == userID && mk.hostID == st.hostID {
			ms.above = 0
			ms.below = 0
			e.metricState[mk] = ms
		}
	}
	e.mu.Unlock()
}

// RemoveNode removes a deleted node from offline and metric state tracking.
func (e *AlertEngine) RemoveNode(userID, nodeID string) {
	if userID == "" || nodeID == "" {
		return
	}
	hostID := NodeHostUUID(nodeID)
	e.mu.Lock()
	delete(e.nodeStates, nodePresenceKey{userID: userID, nodeID: nodeID})
	for mk := range e.metricState {
		if mk.userID == userID && mk.hostID == hostID {
			delete(e.metricState, mk)
		}
	}
	e.mu.Unlock()
}

// RemoveUser removes all alert state for a deleted or disabled user.
func (e *AlertEngine) RemoveUser(userID string) {
	if userID == "" {
		return
	}
	e.mu.Lock()
	delete(e.rulesCache, userID)
	for nk := range e.nodeStates {
		if nk.userID == userID {
			delete(e.nodeStates, nk)
		}
	}
	for mk := range e.metricState {
		if mk.userID == userID {
			delete(e.metricState, mk)
		}
	}
	e.mu.Unlock()
}

// EvaluateOfflineStates checks all tracked netd nodes against per-user offlineSeconds (> 30s default)
// and offlineRecoverySeconds (>= 15s default).
func (e *AlertEngine) EvaluateOfflineStates(now time.Time) []AlertNotification {
	e.mu.Lock()
	userIDs := make(map[string]struct{})
	for k := range e.nodeStates {
		userIDs[k.userID] = struct{}{}
	}
	e.mu.Unlock()

	if len(userIDs) == 0 {
		return nil
	}

	configs := make(map[string]proto.AlertRulesConfig, len(userIDs))
	for uid := range userIDs {
		configs[uid] = e.GetRulesConfig(uid)
	}

	type emittedPair struct {
		userID string
		ev     AlertNotification
	}
	var pairs []emittedPair

	e.mu.Lock()
	for _, st := range e.nodeStates {
		cfg := configs[st.userID]
		if !cfg.Enabled || !cfg.OfflineEnabled {
			continue
		}
		offlineDur := time.Duration(cfg.OfflineSeconds) * time.Second
		recovDur := time.Duration(cfg.OfflineRecoverySeconds) * time.Second
		cooldownDur := time.Duration(cfg.CooldownSeconds) * time.Second

		if !st.online && !st.disconnectedAt.IsZero() && !st.alertActive {
			elapsed := now.Sub(st.disconnectedAt)
			if elapsed > offlineDur {
				cooled := st.lastTriggeredAt.IsZero() || now.Sub(st.lastTriggeredAt) >= cooldownDur
				if cooled {
					ev := buildOfflineNotification(st.hostID, st.nodeName, AlertKindTriggered, elapsed.Seconds(), float64(cfg.OfflineSeconds), now)
					st.alertActive = true
					st.lastTriggeredAt = now
					pairs = append(pairs, emittedPair{userID: st.userID, ev: ev})
				}
			}
		} else if st.online && !st.connectedAt.IsZero() && st.alertActive {
			if now.Sub(st.connectedAt) >= recovDur {
				ev := buildOfflineNotification(st.hostID, st.nodeName, AlertKindRecovered, 0, float64(cfg.OfflineRecoverySeconds), now)
				st.alertActive = false
				pairs = append(pairs, emittedPair{userID: st.userID, ev: ev})
			}
		}
	}
	e.mu.Unlock()

	out := make([]AlertNotification, 0, len(pairs))
	for _, p := range pairs {
		e.persistAndEnqueue(p.userID, p.ev)
		out = append(out, p.ev)
	}
	return out
}

func (e *AlertEngine) runOfflineTicker() {
	ticker := time.NewTicker(time.Second)
	defer ticker.Stop()
	for {
		select {
		case <-e.ctx.Done():
			return
		case now := <-ticker.C:
			e.EvaluateOfflineStates(now.UTC())
		}
	}
}

func (e *AlertEngine) persistAndEnqueue(userID string, ev AlertNotification) {
	if e.db != nil && userID != "" {
		rec := AlertEventModel{
			ID:        ev.ID,
			UserID:    userID,
			HostID:    ev.HostID,
			HostName:  ev.HostName,
			Metric:    ev.Metric,
			Kind:      ev.Kind,
			Value:     ev.Value,
			Threshold: ev.Threshold,
			Message:   ev.Message,
			SampledAt: ev.SampledAt.UnixMilli(),
			CreatedAt: ev.CreatedAt,
		}
		if err := e.db.Create(&rec).Error; err == nil {
			e.pruneOldEvents(userID)
		}
	}

	select {
	case e.queue <- alertDispatchJob{userID: userID, ev: ev}:
	default:
		// Bounded queue full: drop oldest or skip rather than blocking telemetry ingestion.
	}
}

func (e *AlertEngine) pruneOldEvents(userID string) {
	var total int64
	if err := e.db.Model(&AlertEventModel{}).Where("user_id = ?", userID).Count(&total).Error; err != nil {
		return
	}
	if total <= maxStoredEventsPerUser+25 {
		return
	}
	var cutoffRows []AlertEventModel
	if err := e.db.Select("id").Where("user_id = ?", userID).
		Order("created_at DESC").Offset(maxStoredEventsPerUser).Limit(100).
		Find(&cutoffRows).Error; err == nil && len(cutoffRows) > 0 {
		ids := make([]string, 0, len(cutoffRows))
		for _, r := range cutoffRows {
			ids = append(ids, r.ID)
		}
		_ = e.db.Where("id IN ?", ids).Delete(&AlertEventModel{}).Error
	}
}

func (e *AlertEngine) runWorker() {
	for {
		select {
		case <-e.ctx.Done():
			return
		case job := <-e.queue:
			notifiers := e.Notifiers()
			for _, n := range notifiers {
				notifyCtx, cancel := context.WithTimeout(e.ctx, 10*time.Second)
				_ = n.Notify(notifyCtx, job.userID, job.ev)
				cancel()
			}
		}
	}
}

func metricChineseLabel(metric string) string {
	switch metric {
	case AlertMetricCPU:
		return "CPU"
	case AlertMetricMemory:
		return "内存"
	case AlertMetricDisk:
		return "磁盘"
	case AlertMetricOffline:
		return "离线"
	case AlertMetricSecurity:
		return "安全"
	default:
		return metric
	}
}

// EmitSecurityEvent persists a high-priority security audit alert and dispatches it immediately
// to all registered notification channels (including Time-Sensitive APNs push to iPhone / Watch).
func (e *AlertEngine) EmitSecurityEvent(userID, hostID, hostName, title, body string, now time.Time) AlertNotification {
	if now.IsZero() {
		now = time.Now().UTC()
	}
	if strings.TrimSpace(hostID) == "" {
		hostID = NodeHostUUID("security:" + userID)
	}
	if strings.TrimSpace(hostName) == "" {
		hostName = "账号安全中心"
	}
	ev := AlertNotification{
		ID:        uuid.NewString(),
		HostID:    hostID,
		HostName:  sanitizeSnapshotName(hostName),
		Metric:    AlertMetricSecurity,
		Kind:      AlertKindTriggered,
		Value:     1,
		Threshold: 1,
		Title:     title,
		Body:      body,
		Message:   body,
		SampledAt: now.UTC(),
		CreatedAt: now.UTC(),
	}
	if userID != "" {
		e.persistAndEnqueue(userID, ev)
	}
	return ev
}

func buildMetricNotification(hostID, hostName, metric, kind string, val, threshold float64, sampledAt, now time.Time) AlertNotification {
	if hostName == "" {
		hostName = "服务器"
	}
	label := metricChineseLabel(metric)
	var title, body string
	if kind == AlertKindTriggered {
		title = fmt.Sprintf("%s · %s负载过高", hostName, label)
		body = fmt.Sprintf("%s持续达到 %.1f%%（告警阈值 %.0f%%）", label, val, threshold)
	} else {
		title = fmt.Sprintf("%s · %s已恢复正常", hostName, label)
		body = fmt.Sprintf("%s已回落至 %.1f%%", label, val)
	}
	return AlertNotification{
		ID:        uuid.NewString(),
		HostID:    hostID,
		HostName:  hostName,
		Metric:    metric,
		Kind:      kind,
		Value:     math.Round(val*10) / 10,
		Threshold: threshold,
		Title:     title,
		Body:      body,
		Message:   body,
		SampledAt: sampledAt.UTC(),
		CreatedAt: now.UTC(),
	}
}

func buildOfflineNotification(hostID, hostName, kind string, elapsedSec, thresholdSec float64, now time.Time) AlertNotification {
	if hostName == "" {
		hostName = "Mesh 节点"
	}
	var title, body string
	if kind == AlertKindTriggered {
		title = fmt.Sprintf("%s · 节点离线告警", hostName)
		body = fmt.Sprintf("节点已断开连接超过 %.0f 秒", thresholdSec)
	} else {
		title = fmt.Sprintf("%s · 节点恢复在线", hostName)
		body = "节点已重新连接并稳定在线"
	}
	return AlertNotification{
		ID:        uuid.NewString(),
		HostID:    hostID,
		HostName:  hostName,
		Metric:    AlertMetricOffline,
		Kind:      kind,
		Value:     math.Round(elapsedSec*10) / 10,
		Threshold: thresholdSec,
		Title:     title,
		Body:      body,
		Message:   body,
		SampledAt: now.UTC(),
		CreatedAt: now.UTC(),
	}
}

// ============================================================================
// HTTP Handlers: Device Push Tokens & Alert Rules / Events
// ============================================================================

func normalizeHexDeviceToken(raw string) (string, error) {
	cleaned := strings.NewReplacer(" ", "", "<", "", ">", "", "-", "").Replace(strings.TrimSpace(raw))
	if len(cleaned) < 32 || len(cleaned) > 256 || len(cleaned)%2 != 0 {
		return "", errors.New("deviceToken must be a valid hex APNs token (32..256 hex chars)")
	}
	if _, err := hex.DecodeString(cleaned); err != nil {
		return "", errors.New("deviceToken must contain valid hexadecimal characters")
	}
	return strings.ToLower(cleaned), nil
}

func (s *Server) handleRegisterPushToken(w http.ResponseWriter, r *http.Request, user *UserModel) {
	var req struct {
		proto.PushTokenRegisterRequest
		TokenKind  string `json:"tokenKind"`
		ActivityID string `json:"activityId"`
	}
	if err := decodeJSONBody(r, &req); err != nil {
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}
	devToken, err := normalizeHexDeviceToken(req.DeviceToken)
	if err != nil {
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}
	tokenKind := strings.ToLower(strings.TrimSpace(req.TokenKind))
	if tokenKind == "" {
		tokenKind = PushTokenKindAlert
	}
	if !isValidPushTokenKind(tokenKind) {
		writeError(w, http.StatusBadRequest, "invalid tokenKind (expected alert, live_activity_update, or live_activity_start)")
		return
	}
	activityID := strings.TrimSpace(req.ActivityID)
	if len(activityID) > 128 {
		writeError(w, http.StatusBadRequest, "activityId cannot exceed 128 characters")
		return
	}

	st := s.getSettings()
	bundleID := strings.TrimSpace(req.BundleID)
	if bundleID == "" {
		bundleID = strings.TrimSpace(st.APNsBundleID)
	}
	if bundleID == "" {
		bundleID = proto.DefaultIOSBundleID
	}

	platform := strings.ToLower(strings.TrimSpace(req.Platform))
	if platform == "" {
		platform = "ios"
	}

	env := strings.ToLower(strings.TrimSpace(req.Environment))
	if env == "" {
		env = strings.ToLower(strings.TrimSpace(st.APNsEnvironment))
	}
	if env != "sandbox" && env != "production" {
		env = "production"
	}

	devName := sanitizeSnapshotName(req.DeviceName)
	now := time.Now().UTC()

	var existing PushDeviceTokenModel
	err = s.db.Where("device_token = ?", devToken).First(&existing).Error
	if err == nil {
		if existing.UserID != user.ID {
			writeError(w, http.StatusForbidden, "push device token belongs to another account")
			return
		}
		existing.BundleID = bundleID
		existing.Platform = platform
		existing.Environment = env
		existing.DeviceName = devName
		existing.TokenKind = tokenKind
		existing.ActivityID = activityID
		existing.UpdatedAt = now
		if saveErr := s.db.Save(&existing).Error; saveErr != nil {
			writeError(w, http.StatusInternalServerError, "failed to update push token")
			return
		}
		writeJSON(w, http.StatusOK, map[string]bool{"ok": true})
		return
	}
	if !errors.Is(err, gorm.ErrRecordNotFound) {
		writeError(w, http.StatusInternalServerError, "database error")
		return
	}

	rec := PushDeviceTokenModel{
		ID:          uuid.NewString(),
		UserID:      user.ID,
		DeviceToken: devToken,
		BundleID:    bundleID,
		Platform:    platform,
		Environment: env,
		DeviceName:  devName,
		TokenKind:   tokenKind,
		ActivityID:  activityID,
		CreatedAt:   now,
		UpdatedAt:   now,
	}
	if err := s.db.Create(&rec).Error; err != nil {
		writeError(w, http.StatusInternalServerError, "failed to register push token")
		return
	}
	writeJSON(w, http.StatusOK, map[string]bool{"ok": true})
}

func (s *Server) handleDeletePushToken(w http.ResponseWriter, r *http.Request, user *UserModel) {
	rawTok := strings.TrimSpace(r.URL.Query().Get("deviceToken"))
	if rawTok == "" && r.Body != nil {
		defer r.Body.Close()
		var body struct {
			DeviceToken string `json:"deviceToken"`
		}
		data, _ := io.ReadAll(io.LimitReader(r.Body, 64*1024))
		if len(bytesTrimSpace(data)) > 0 {
			_ = json.Unmarshal(data, &body)
			rawTok = strings.TrimSpace(body.DeviceToken)
		}
	}

	if rawTok != "" {
		normTok, err := normalizeHexDeviceToken(rawTok)
		if err != nil {
			writeError(w, http.StatusBadRequest, err.Error())
			return
		}
		_ = s.db.Where("user_id = ? AND device_token = ?", user.ID, normTok).Delete(&PushDeviceTokenModel{}).Error
	} else {
		_ = s.db.Where("user_id = ?", user.ID).Delete(&PushDeviceTokenModel{}).Error
	}
	writeJSON(w, http.StatusOK, map[string]bool{"ok": true})
}

func bytesTrimSpace(b []byte) []byte {
	return []byte(strings.TrimSpace(string(b)))
}

func (s *Server) handleGetAlertRules(w http.ResponseWriter, r *http.Request, user *UserModel) {
	cfg := s.alerts.GetRulesConfig(user.ID)
	writeJSON(w, http.StatusOK, cfg)
}

func (s *Server) handlePutAlertRules(w http.ResponseWriter, r *http.Request, user *UserModel) {
	var patch struct {
		Enabled                *bool                  `json:"enabled"`
		CPUThreshold           *float64               `json:"cpuThreshold"`
		MemoryThreshold        *float64               `json:"memoryThreshold"`
		DiskThreshold          *float64               `json:"diskThreshold"`
		RecoveryDelta          *float64               `json:"recoveryDelta"`
		ConsecutiveSamples     *int                   `json:"consecutiveSamples"`
		CooldownSeconds        *int                   `json:"cooldownSeconds"`
		Cooldown               *int                   `json:"cooldown"`
		OfflineEnabled         *bool                  `json:"offlineEnabled"`
		OfflineSeconds         *int                   `json:"offlineSeconds"`
		OfflineRecoverySeconds *int                   `json:"offlineRecoverySeconds"`
		Rules                  *[]proto.AlertRuleItem `json:"rules"`
	}
	if err := decodeJSONBody(r, &patch); err != nil {
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}

	cur := s.alerts.GetRulesConfig(user.ID)
	if patch.Enabled != nil {
		cur.Enabled = *patch.Enabled
	}
	if patch.CPUThreshold != nil {
		if *patch.CPUThreshold < 1 || *patch.CPUThreshold > 100 {
			writeError(w, http.StatusBadRequest, "cpuThreshold must be between 1 and 100")
			return
		}
		cur.CPUThreshold = *patch.CPUThreshold
	}
	if patch.MemoryThreshold != nil {
		if *patch.MemoryThreshold < 1 || *patch.MemoryThreshold > 100 {
			writeError(w, http.StatusBadRequest, "memoryThreshold must be between 1 and 100")
			return
		}
		cur.MemoryThreshold = *patch.MemoryThreshold
	}
	if patch.DiskThreshold != nil {
		if *patch.DiskThreshold < 1 || *patch.DiskThreshold > 100 {
			writeError(w, http.StatusBadRequest, "diskThreshold must be between 1 and 100")
			return
		}
		cur.DiskThreshold = *patch.DiskThreshold
	}
	if patch.RecoveryDelta != nil {
		if *patch.RecoveryDelta < 0 || *patch.RecoveryDelta > 50 {
			writeError(w, http.StatusBadRequest, "recoveryDelta must be between 0 and 50")
			return
		}
		cur.RecoveryDelta = *patch.RecoveryDelta
	}
	if patch.ConsecutiveSamples != nil {
		if *patch.ConsecutiveSamples < 1 || *patch.ConsecutiveSamples > 100 {
			writeError(w, http.StatusBadRequest, "consecutiveSamples must be between 1 and 100")
			return
		}
		cur.ConsecutiveSamples = *patch.ConsecutiveSamples
	}
	if patch.CooldownSeconds != nil {
		if *patch.CooldownSeconds < 0 || *patch.CooldownSeconds > 86400*7 {
			writeError(w, http.StatusBadRequest, "cooldownSeconds out of range")
			return
		}
		cur.CooldownSeconds = *patch.CooldownSeconds
	} else if patch.Cooldown != nil {
		if *patch.Cooldown < 0 || *patch.Cooldown > 86400*7 {
			writeError(w, http.StatusBadRequest, "cooldown out of range")
			return
		}
		cur.CooldownSeconds = *patch.Cooldown
	}
	if patch.OfflineEnabled != nil {
		cur.OfflineEnabled = *patch.OfflineEnabled
	}
	if patch.OfflineSeconds != nil {
		if *patch.OfflineSeconds < 5 || *patch.OfflineSeconds > 86400 {
			writeError(w, http.StatusBadRequest, "offlineSeconds must be between 5 and 86400")
			return
		}
		cur.OfflineSeconds = *patch.OfflineSeconds
	}
	if patch.OfflineRecoverySeconds != nil {
		if *patch.OfflineRecoverySeconds < 1 || *patch.OfflineRecoverySeconds > 3600 {
			writeError(w, http.StatusBadRequest, "offlineRecoverySeconds must be between 1 and 3600")
			return
		}
		cur.OfflineRecoverySeconds = *patch.OfflineRecoverySeconds
	}
	if patch.Rules != nil && len(*patch.Rules) > 0 {
		cur.Rules = *patch.Rules
	} else {
		// Rebuild rules slice from updated flat thresholds
		cur.Rules = nil
	}

	saved, err := s.alerts.SaveRulesConfig(user.ID, cur)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "failed to save alert rules")
		return
	}
	writeJSON(w, http.StatusOK, saved)
}

func (s *Server) handleGetAlertEvents(w http.ResponseWriter, r *http.Request, user *UserModel) {
	limit := 50
	if q := strings.TrimSpace(r.URL.Query().Get("limit")); q != "" {
		if v, err := strconv.Atoi(q); err == nil && v > 0 {
			limit = v
		}
	}
	if limit > maxStoredEventsPerUser {
		limit = maxStoredEventsPerUser
	}

	var rows []AlertEventModel
	_ = s.db.Where("user_id = ?", user.ID).Order("created_at DESC").Limit(limit).Find(&rows).Error

	events := make([]proto.AlertEventInfo, 0, len(rows))
	for i := range rows {
		events = append(events, rows[i].ToProto())
	}
	writeJSON(w, http.StatusOK, map[string]any{"events": events})
}
