package aiops

import (
	"crypto/hmac"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"net/url"
	"regexp"
	"strings"
	"sync"
	"time"
	"unicode/utf8"

	"sshmon/mesh/proto"
)

const (
	// DefaultTriageCooldown is the mandatory 30-minute auto-triage suppression window.
	DefaultTriageCooldown    = 30 * time.Minute
	DefaultTriageCooldownSec = 1800
	MaxTriageCooldownSec     = 24 * 60 * 60

	DefaultDailyBudget = 10
	MaxDailyBudgetCap  = 200

	MaxToolRoundsCap  = 8
	MaxDurationSecCap = 90

	// DefaultWebhookMaxSkew bounds optional webhook timestamp replay skew to +/- 5 minutes.
	DefaultWebhookMaxSkew   = 5 * time.Minute
	defaultReplayTTL        = 24 * time.Hour
	maxReplayEntries        = 4096
	maxTrackedIncidentKeys  = 2048
	maxTrackedCooldownPairs = 2048
)

var (
	ErrInvalidBotConfig       = errors.New("invalid AIOps bot config")
	ErrTriageDeduplicated     = errors.New("auto-triage suppressed by cooldown or active incident dedup")
	ErrConcurrentTriageActive = errors.New("node already has an active triage session")
	ErrDailyBudgetExceeded    = errors.New("AIOps daily auto-triage budget exceeded")
	ErrWebhookSecretMissing   = errors.New("webhook HMAC secret is not configured")
	ErrWebhookSignatureBad    = errors.New("invalid webhook HMAC-SHA256 signature")
	ErrWebhookReplay          = errors.New("duplicate webhook delivery id")
	ErrWebhookTimestampSkew   = errors.New("webhook timestamp outside allowed skew window")
	ErrUnsupportedProvider    = errors.New("unsupported webhook provider")
	ErrUnsupportedChannel     = errors.New("unsupported outbound webhook channel")

	safeBotIDRegex = regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9._:-]{0,127}$`)
)

// TriggerKind enumerates supported AIOps bot trigger sources matching SSHMonKit.
type TriggerKind string

const (
	TriggerCron          TriggerKind = "cron"
	TriggerWebhookGitHub TriggerKind = "webhook_github"
	TriggerWebhookSentry TriggerKind = "webhook_sentry"
	TriggerAlert         TriggerKind = "alert"
)

// Valid reports whether k is a canonical TriggerKind.
func (k TriggerKind) Valid() bool {
	switch k {
	case TriggerCron, TriggerWebhookGitHub, TriggerWebhookSentry, TriggerAlert:
		return true
	default:
		return false
	}
}

// OutboundChannel enumerates supported redacted outbound webhook channels.
type OutboundChannel string

const (
	ChannelSlack    OutboundChannel = "slack"
	ChannelFeishu   OutboundChannel = "feishu"
	ChannelDingTalk OutboundChannel = "dingtalk"
	ChannelGeneric  OutboundChannel = "generic"
)

// Valid reports whether c is a canonical OutboundChannel.
func (c OutboundChannel) Valid() bool {
	switch c {
	case ChannelSlack, ChannelFeishu, ChannelDingTalk, ChannelGeneric:
		return true
	default:
		return false
	}
}

// AIOpsBotConfig persists configuration for one strictly read-only AIOps bot.
// AutoTriggerEnabled ALWAYS defaults to false and must be explicitly enabled by the user.
type AIOpsBotConfig struct {
	ID                 string          `json:"id"`
	Name               string          `json:"name"`
	Enabled            bool            `json:"enabled"`
	AutoTriggerEnabled bool            `json:"autoTriggerEnabled"`
	TriggerKind        TriggerKind     `json:"triggerKind"`
	CronExpression     string          `json:"cronExpression,omitempty"`
	OutboundChannel    OutboundChannel `json:"outboundChannel"`
	TriageCooldownSec  int             `json:"triageCooldownSec"`
	DailyBudget        int             `json:"dailyBudget"`
	MaxToolRounds      int             `json:"maxToolRounds"`
	MaxDurationSec     int             `json:"maxDurationSec"`
	SoulSummary        string          `json:"soulSummary,omitempty"`
	MemoryEntriesCount int             `json:"memoryEntriesCount"`
}

// NormalizeBotConfig validates and applies safe defaults/hard caps to cfg without ever
// implicitly turning AutoTriggerEnabled on.
func NormalizeBotConfig(cfg AIOpsBotConfig) (AIOpsBotConfig, error) {
	id := strings.TrimSpace(cfg.ID)
	if id == "" {
		id = newRandomID("bot")
	}
	if !safeBotIDRegex.MatchString(id) || hasControlChars(id) {
		return AIOpsBotConfig{}, fmt.Errorf("%w: invalid bot id", ErrInvalidBotConfig)
	}
	name := strings.TrimSpace(cfg.Name)
	if name == "" || len(name) > 128 || !utf8.ValidString(name) || hasControlChars(name) {
		return AIOpsBotConfig{}, fmt.Errorf("%w: name must be 1..128 printable UTF-8 bytes", ErrInvalidBotConfig)
	}
	tk := cfg.TriggerKind
	if tk == "" {
		tk = TriggerAlert
	}
	if !tk.Valid() {
		return AIOpsBotConfig{}, fmt.Errorf("%w: unsupported triggerKind %q", ErrInvalidBotConfig, tk)
	}
	cronExpr := strings.TrimSpace(cfg.CronExpression)
	if tk == TriggerCron {
		sched, err := ParseCron(cronExpr)
		if err != nil {
			return AIOpsBotConfig{}, fmt.Errorf("%w: %v", ErrInvalidBotConfig, err)
		}
		cronExpr = sched.String()
	} else if cronExpr != "" {
		sched, err := ParseCron(cronExpr)
		if err != nil {
			return AIOpsBotConfig{}, fmt.Errorf("%w: %v", ErrInvalidBotConfig, err)
		}
		cronExpr = sched.String()
	}
	ch := cfg.OutboundChannel
	if ch == "" {
		ch = ChannelGeneric
	}
	if !ch.Valid() {
		return AIOpsBotConfig{}, fmt.Errorf("%w: unsupported outboundChannel %q", ErrInvalidBotConfig, ch)
	}
	cooldown := cfg.TriageCooldownSec
	if cooldown <= 0 {
		cooldown = DefaultTriageCooldownSec
	}
	if cooldown > MaxTriageCooldownSec {
		cooldown = MaxTriageCooldownSec
	}
	budget := cfg.DailyBudget
	if budget <= 0 {
		budget = DefaultDailyBudget
	}
	if budget > MaxDailyBudgetCap {
		budget = MaxDailyBudgetCap
	}
	rounds := cfg.MaxToolRounds
	if rounds <= 0 || rounds > MaxToolRoundsCap {
		rounds = MaxToolRoundsCap
	}
	dur := cfg.MaxDurationSec
	if dur <= 0 || dur > MaxDurationSecCap {
		dur = MaxDurationSecCap
	}
	memCount := cfg.MemoryEntriesCount
	if memCount < 0 {
		memCount = 0
	}
	return AIOpsBotConfig{
		ID:                 id,
		Name:               proto.RedactPreview(name, 128),
		Enabled:            cfg.Enabled,
		AutoTriggerEnabled: cfg.AutoTriggerEnabled,
		TriggerKind:        tk,
		CronExpression:     cronExpr,
		OutboundChannel:    ch,
		TriageCooldownSec:  cooldown,
		DailyBudget:        budget,
		MaxToolRounds:      rounds,
		MaxDurationSec:     dur,
		SoulSummary:        proto.RedactPreview(cfg.SoulSummary, 280),
		MemoryEntriesCount: memCount,
	}, nil
}

// IncidentKey constructs the canonical deduplication key (nodeID, metricKind, activeIncidentID).
func IncidentKey(nodeID, metricKind, incidentID string) string {
	return strings.TrimSpace(nodeID) + "|" + strings.ToLower(strings.TrimSpace(metricKind)) + "|" + strings.TrimSpace(incidentID)
}

type flappingWindow struct {
	triggeredAt time.Time
	lastSeenAt  time.Time
}

// TriggerEngine enforces the 30m auto-triage cooldown, (nodeID, metricKind, incidentID) dedup,
// continuous flapping suppression (60 alerts @ 1/min over 1h -> 1 auto-triage),
// max 1 concurrent triage per node, and per-UTC-day budget tracking.
type TriggerEngine struct {
	mu              sync.Mutex
	cooldown        time.Duration
	dailyBudget     int
	nowFn           func() time.Time
	activeByNode    map[string]int
	activeIncidents map[string]time.Time      // key: node|metric|incidentId
	pairWindows     map[string]flappingWindow // key: node|metric
	dailyCounts     map[string]int            // key: YYYY-MM-DD (UTC)
}

// NewTriggerEngine returns a TriggerEngine defaulting to 30m cooldown and daily budget 10.
func NewTriggerEngine(cooldown time.Duration, dailyBudget int) *TriggerEngine {
	if cooldown <= 0 {
		cooldown = DefaultTriageCooldown
	}
	if dailyBudget <= 0 {
		dailyBudget = DefaultDailyBudget
	}
	return &TriggerEngine{
		cooldown:        cooldown,
		dailyBudget:     dailyBudget,
		nowFn:           func() time.Time { return time.Now().UTC() },
		activeByNode:    make(map[string]int),
		activeIncidents: make(map[string]time.Time),
		pairWindows:     make(map[string]flappingWindow),
		dailyCounts:     make(map[string]int),
	}
}

// SetClockForTest overrides the engine's clock (nil restores time.Now().UTC()).
func (e *TriggerEngine) SetClockForTest(fn func() time.Time) {
	if e == nil {
		return
	}
	e.mu.Lock()
	if fn != nil {
		e.nowFn = fn
	} else {
		e.nowFn = func() time.Time { return time.Now().UTC() }
	}
	e.mu.Unlock()
}

// AcquireResult indicates whether a triage run was admitted or suppressed.
type AcquireResult struct {
	Allowed      bool
	Deduplicated bool
	IncidentKey  string
	Reason       string
	Release      func()
}

// TryAcquire checks concurrency, dedup/cooldown (for auto triggers), and daily budget.
// Callers MUST invoke res.Release() when res.Allowed is true (safe to call once via sync.Once).
func (e *TriggerEngine) TryAcquire(nodeID, metricKind, incidentID string, manual bool, cooldownOverride time.Duration, budgetOverride int) (AcquireResult, error) {
	nID := strings.TrimSpace(nodeID)
	mKind := strings.ToLower(strings.TrimSpace(metricKind))
	incID := strings.TrimSpace(incidentID)
	key := IncidentKey(nID, mKind, incID)
	pairKey := nID + "|" + mKind

	e.mu.Lock()
	defer e.mu.Unlock()

	now := e.nowFn().UTC()
	effCooldown := e.cooldown
	if cooldownOverride > 0 {
		effCooldown = cooldownOverride
	}
	effBudget := e.dailyBudget
	if budgetOverride > 0 {
		effBudget = budgetOverride
	}

	// Always enforce max 1 active triage per node (protects node from overlapping diagnostics).
	if e.activeByNode[nID] >= 1 {
		return AcquireResult{Allowed: false, IncidentKey: key, Reason: "concurrent triage active"}, ErrConcurrentTriageActive
	}

	if !manual {
		// 1. Explicit active incident dedup: suppress repeat alerts for the same active incidentID.
		if incID != "" {
			if _, exists := e.activeIncidents[key]; exists {
				e.activeIncidents[key] = now
				if pw, ok := e.pairWindows[pairKey]; ok {
					pw.lastSeenAt = now
					e.pairWindows[pairKey] = pw
				}
				return AcquireResult{
					Allowed:      false,
					Deduplicated: true,
					IncidentKey:  key,
					Reason:       "active incident already triaged",
				}, nil
			}
		}

		// 2. Cooldown & continuous flapping window: if the same (node, metric) fired within
		// effCooldown of the last observed alert, slide lastSeenAt and deduplicate so an alert
		// flapping continuously every minute for 1 hour triggers ONLY 1 auto-triage.
		if pw, ok := e.pairWindows[pairKey]; ok {
			if now.Sub(pw.triggeredAt) < effCooldown || now.Sub(pw.lastSeenAt) < effCooldown {
				pw.lastSeenAt = now
				e.pairWindows[pairKey] = pw
				return AcquireResult{
					Allowed:      false,
					Deduplicated: true,
					IncidentKey:  key,
					Reason:       "suppressed by triage cooldown",
				}, nil
			}
		}

		// 3. Per-UTC-day auto-triage budget check.
		dayKey := now.Format("2006-01-02")
		e.pruneDailyCountsLocked(dayKey)
		if e.dailyCounts[dayKey] >= effBudget {
			return AcquireResult{
				Allowed:     false,
				IncidentKey: key,
				Reason:      "daily auto-triage budget exceeded",
			}, ErrDailyBudgetExceeded
		}
		e.dailyCounts[dayKey]++

		if incID != "" {
			if len(e.activeIncidents) >= maxTrackedIncidentKeys {
				e.evictOldestIncidentLocked()
			}
			e.activeIncidents[key] = now
		}
		if len(e.pairWindows) >= maxTrackedCooldownPairs {
			e.evictOldestPairLocked()
		}
		e.pairWindows[pairKey] = flappingWindow{triggeredAt: now, lastSeenAt: now}
	}

	e.activeByNode[nID]++
	var once sync.Once
	release := func() {
		once.Do(func() {
			e.mu.Lock()
			if e.activeByNode[nID] <= 1 {
				delete(e.activeByNode, nID)
			} else {
				e.activeByNode[nID]--
			}
			e.mu.Unlock()
		})
	}
	return AcquireResult{
		Allowed:     true,
		IncidentKey: key,
		Release:     release,
	}, nil
}

// ResolveIncident clears an active incidentID dedup record upon alert recovery.
func (e *TriggerEngine) ResolveIncident(nodeID, metricKind, incidentID string) {
	if e == nil || strings.TrimSpace(incidentID) == "" {
		return
	}
	key := IncidentKey(nodeID, metricKind, incidentID)
	e.mu.Lock()
	delete(e.activeIncidents, key)
	e.mu.Unlock()
}

// DailyUsed returns the number of auto-triage runs consumed on t's UTC date.
func (e *TriggerEngine) DailyUsed(t time.Time) int {
	if e == nil {
		return 0
	}
	e.mu.Lock()
	defer e.mu.Unlock()
	if t.IsZero() {
		t = e.nowFn().UTC()
	}
	return e.dailyCounts[t.UTC().Format("2006-01-02")]
}

func (e *TriggerEngine) pruneDailyCountsLocked(today string) {
	for k := range e.dailyCounts {
		if k != today {
			delete(e.dailyCounts, k)
		}
	}
}

func (e *TriggerEngine) evictOldestIncidentLocked() {
	var oldestKey string
	var oldest time.Time
	first := true
	for k, v := range e.activeIncidents {
		if first || v.Before(oldest) {
			oldestKey = k
			oldest = v
			first = false
		}
	}
	if !first {
		delete(e.activeIncidents, oldestKey)
	}
}

func (e *TriggerEngine) evictOldestPairLocked() {
	var oldestKey string
	var oldest time.Time
	first := true
	for k, v := range e.pairWindows {
		if first || v.lastSeenAt.Before(oldest) {
			oldestKey = k
			oldest = v.lastSeenAt
			first = false
		}
	}
	if !first {
		delete(e.pairWindows, oldestKey)
	}
}

// VerifyGitHubWebhookHMAC verifies `X-Hub-Signature-256: sha256=<64-hex>` using constant-time hmac.Equal.
func VerifyGitHubWebhookHMAC(secret string, body []byte, sigHeader string) error {
	if strings.TrimSpace(secret) == "" {
		return ErrWebhookSecretMissing
	}
	hdr := strings.TrimSpace(sigHeader)
	if !strings.HasPrefix(hdr, "sha256=") {
		return ErrWebhookSignatureBad
	}
	hexSig := strings.TrimPrefix(hdr, "sha256=")
	if len(hexSig) != sha256.Size*2 {
		return ErrWebhookSignatureBad
	}
	got, err := hex.DecodeString(hexSig)
	if err != nil || len(got) != sha256.Size {
		return ErrWebhookSignatureBad
	}
	mac := hmac.New(sha256.New, []byte(secret))
	_, _ = mac.Write(body)
	expected := mac.Sum(nil)
	if !hmac.Equal(expected, got) {
		return ErrWebhookSignatureBad
	}
	return nil
}

// VerifySentryWebhookHMAC verifies `Sentry-Hook-Signature: <64-hex>` using constant-time hmac.Equal.
func VerifySentryWebhookHMAC(secret string, body []byte, sigHeader string) error {
	if strings.TrimSpace(secret) == "" {
		return ErrWebhookSecretMissing
	}
	hexSig := strings.TrimSpace(sigHeader)
	if len(hexSig) != sha256.Size*2 {
		return ErrWebhookSignatureBad
	}
	got, err := hex.DecodeString(hexSig)
	if err != nil || len(got) != sha256.Size {
		return ErrWebhookSignatureBad
	}
	mac := hmac.New(sha256.New, []byte(secret))
	_, _ = mac.Write(body)
	expected := mac.Sum(nil)
	if !hmac.Equal(expected, got) {
		return ErrWebhookSignatureBad
	}
	return nil
}

// ComputeWebhookHMAC computes the raw lowercase hex HMAC-SHA256 digest of body under secret.
func ComputeWebhookHMAC(secret string, body []byte) string {
	mac := hmac.New(sha256.New, []byte(secret))
	_, _ = mac.Write(body)
	return hex.EncodeToString(mac.Sum(nil))
}

// WebhookReplayGuard tracks recently seen inbound webhook delivery IDs and enforces
// optional timestamp skew limits to block replay attacks.
type WebhookReplayGuard struct {
	mu      sync.Mutex
	ttl     time.Duration
	maxSkew time.Duration
	maxSize int
	seen    map[string]time.Time
}

// NewWebhookReplayGuard constructs a bounded replay guard (24h TTL, +/-5m timestamp skew, 4096 cap).
func NewWebhookReplayGuard(ttl, maxSkew time.Duration) *WebhookReplayGuard {
	if ttl <= 0 {
		ttl = defaultReplayTTL
	}
	if maxSkew <= 0 {
		maxSkew = DefaultWebhookMaxSkew
	}
	return &WebhookReplayGuard{
		ttl:     ttl,
		maxSkew: maxSkew,
		maxSize: maxReplayEntries,
		seen:    make(map[string]time.Time),
	}
}

// CheckAndRemember rejects stale/future timestamps (when tsUnix > 0) and duplicate (provider, deliveryID).
func (g *WebhookReplayGuard) CheckAndRemember(provider, deliveryID string, tsUnix int64, now time.Time) error {
	if g == nil {
		return nil
	}
	if now.IsZero() {
		now = time.Now().UTC()
	}
	if tsUnix < 0 {
		return ErrWebhookTimestampSkew
	}
	if tsUnix > 0 {
		diff := now.Sub(time.Unix(tsUnix, 0).UTC())
		if diff < -g.maxSkew || diff > g.maxSkew {
			return ErrWebhookTimestampSkew
		}
	}
	id := strings.TrimSpace(deliveryID)
	if id == "" {
		return nil
	}
	key := strings.ToLower(strings.TrimSpace(provider)) + ":" + id

	g.mu.Lock()
	defer g.mu.Unlock()

	if exp, exists := g.seen[key]; exists && now.Before(exp) {
		return ErrWebhookReplay
	}
	for k, exp := range g.seen {
		if !now.Before(exp) {
			delete(g.seen, k)
		}
	}
	for len(g.seen) >= g.maxSize {
		var oldestKey string
		var oldestExp time.Time
		first := true
		for k, exp := range g.seen {
			if first || exp.Before(oldestExp) {
				oldestKey = k
				oldestExp = exp
				first = false
			}
		}
		if first {
			break
		}
		delete(g.seen, oldestKey)
	}
	g.seen[key] = now.Add(g.ttl)
	return nil
}

// FormatOutboundWebhook builds a redacted metadata-only JSON payload for slack, feishu, dingtalk, or generic.
// Raw secrets and unredacted command outputs are strictly excluded; every suggested fix states Ed25519 approval is required.
func FormatOutboundWebhook(channel OutboundChannel, card AIOpsDiagnosticCard) ([]byte, error) {
	cardID := proto.RedactPreview(card.ID, 64)
	incidentID := proto.RedactPreview(card.IncidentID, 64)
	deepLink := "airtty://aiops/" + url.PathEscape(cardID)
	nodeID := proto.RedactPreview(card.NodeID, 64)
	metric := proto.RedactPreview(card.MetricKind, 48)
	summary := proto.RedactPreview(card.SummaryRedacted, 200)
	rootCause := proto.RedactPreview(card.SuspectedRootCause, 200)
	conf := clampConfidence(card.Confidence)
	title := fmt.Sprintf("AirTTY AIOps Read-Only Triage · %s (%s)", nodeID, metric)
	body := fmt.Sprintf("Summary: %s\nRoot cause (%.0f%%): %s\nSuggested fixes: %d (all require Ed25519 approval, 0 executed)\nDeep link: %s",
		summary, conf*100.0, rootCause, len(card.SuggestedFixCommands), deepLink)

	switch channel {
	case ChannelSlack:
		return json.Marshal(map[string]any{
			"text": title + " — " + summary,
			"blocks": []map[string]any{
				{
					"type": "header",
					"text": map[string]string{"type": "plain_text", "text": proto.RedactPreview(title, 140)},
				},
				{
					"type": "section",
					"text": map[string]string{"type": "mrkdwn", "text": body},
				},
			},
		})
	case ChannelFeishu:
		return json.Marshal(map[string]any{
			"msg_type": "interactive",
			"card": map[string]any{
				"header": map[string]any{
					"title": map[string]string{"tag": "plain_text", "content": proto.RedactPreview(title, 140)},
				},
				"elements": []map[string]any{
					{"tag": "markdown", "content": body},
				},
			},
		})
	case ChannelDingTalk:
		return json.Marshal(map[string]any{
			"msgtype": "markdown",
			"markdown": map[string]string{
				"title": proto.RedactPreview(title, 120),
				"text":  "### " + proto.RedactPreview(title, 120) + "\n\n" + body,
			},
		})
	case ChannelGeneric:
		return json.Marshal(map[string]any{
			"event":                 "aiops.triage.completed",
			"cardId":                cardID,
			"incidentId":            incidentID,
			"nodeId":                nodeID,
			"metricKind":            metric,
			"summaryRedacted":       summary,
			"suspectedRootCause":    rootCause,
			"confidence":            conf,
			"suggestedFixCount":     len(card.SuggestedFixCommands),
			"requiresEd25519Review": true,
			"executed":              false,
			"deepLink":              deepLink,
			"createdAtUnixMs":       card.CreatedAtUnixMs,
		})
	default:
		return nil, fmt.Errorf("%w: %q", ErrUnsupportedChannel, channel)
	}
}
