package server

import (
	"context"
	"sync"
	"time"

	"gorm.io/gorm"

	"sshmon/mesh/proto"
)

const (
	// OutboxMaxAttempts bounds retry attempts before a notification_outbox row is dead-lettered.
	OutboxMaxAttempts = 5

	defaultOutboxPollInterval = 1 * time.Second
	defaultOutboxSendTimeout  = 10 * time.Second
	outboxDispatchBatchSize   = 32
)

var defaultOutboxBackoffSchedule = []time.Duration{
	1 * time.Second,
	5 * time.Second,
	30 * time.Second,
	2 * time.Minute,
}

// DefaultOutboxBackoff returns the exponential retry backoff after the given failed attempt (1-indexed).
func DefaultOutboxBackoff(failedAttempt int) time.Duration {
	if failedAttempt <= 1 {
		return defaultOutboxBackoffSchedule[0]
	}
	idx := failedAttempt - 1
	if idx >= len(defaultOutboxBackoffSchedule) {
		return defaultOutboxBackoffSchedule[len(defaultOutboxBackoffSchedule)-1]
	}
	return defaultOutboxBackoffSchedule[idx]
}

// OutboxSender delivers a single persisted NotificationOutboxModel record.
type OutboxSender func(ctx context.Context, rec NotificationOutboxModel) error

// NotificationOutboxDispatcher reliably delivers persisted notification_outbox records with
// bounded retries, exponential backoff, dead-lettering after OutboxMaxAttempts, and clean shutdown.
type NotificationOutboxDispatcher struct {
	db *gorm.DB

	cfgMu              sync.RWMutex
	sender             OutboxSender
	shouldAutoDispatch func() bool
	backoffFn          func(failedAttempt int) time.Duration
	nowFn              func() time.Time
	pollInterval       time.Duration
	sendTimeout        time.Duration
	maxAttempts        int

	procMu    sync.Mutex
	wakeCh    chan struct{}
	ctx       context.Context
	cancel    context.CancelFunc
	startOnce sync.Once
	closeOnce sync.Once
	wg        sync.WaitGroup
}

// NewNotificationOutboxDispatcher creates a new dispatcher bound to writeDB and sender.
// Call Start() to run background polling, or invoke ProcessDue directly in deterministic tests.
func NewNotificationOutboxDispatcher(db *gorm.DB, sender OutboxSender) *NotificationOutboxDispatcher {
	ctx, cancel := context.WithCancel(context.Background())
	return &NotificationOutboxDispatcher{
		db:           db,
		sender:       sender,
		backoffFn:    DefaultOutboxBackoff,
		nowFn:        func() time.Time { return time.Now().UTC() },
		pollInterval: defaultOutboxPollInterval,
		sendTimeout:  defaultOutboxSendTimeout,
		maxAttempts:  OutboxMaxAttempts,
		wakeCh:       make(chan struct{}, 1),
		ctx:          ctx,
		cancel:       cancel,
	}
}

// SetSender replaces the delivery function (useful for unit tests and custom notification sinks).
func (d *NotificationOutboxDispatcher) SetSender(sender OutboxSender) {
	d.cfgMu.Lock()
	d.sender = sender
	d.cfgMu.Unlock()
}

// SetShouldAutoDispatch installs a predicate controlling whether the background worker
// pulls pending rows automatically (e.g. skip polling when APNs is disabled).
func (d *NotificationOutboxDispatcher) SetShouldAutoDispatch(fn func() bool) {
	d.cfgMu.Lock()
	d.shouldAutoDispatch = fn
	d.cfgMu.Unlock()
}

// SetBackoffFunc overrides the retry backoff schedule (primarily for fast unit tests).
func (d *NotificationOutboxDispatcher) SetBackoffFunc(fn func(failedAttempt int) time.Duration) {
	d.cfgMu.Lock()
	if fn != nil {
		d.backoffFn = fn
	}
	d.cfgMu.Unlock()
}

// SetClockForTest overrides the clock used by background polling.
func (d *NotificationOutboxDispatcher) SetClockForTest(fn func() time.Time) {
	d.cfgMu.Lock()
	if fn != nil {
		d.nowFn = fn
	}
	d.cfgMu.Unlock()
}

// SetPollInterval overrides the background polling interval.
func (d *NotificationOutboxDispatcher) SetPollInterval(interval time.Duration) {
	if interval <= 0 {
		return
	}
	d.cfgMu.Lock()
	d.pollInterval = interval
	d.cfgMu.Unlock()
}

// Start begins the background dispatch loop at most once.
func (d *NotificationOutboxDispatcher) Start() {
	d.startOnce.Do(func() {
		d.wg.Add(1)
		go func() {
			defer d.wg.Done()
			d.runLoop()
		}()
	})
}

// Notify signals the background dispatch loop to check for due records immediately.
func (d *NotificationOutboxDispatcher) Notify() {
	if d == nil {
		return
	}
	select {
	case d.wakeCh <- struct{}{}:
	default:
	}
}

// Close cancels the dispatcher context and waits for the background loop to exit cleanly.
func (d *NotificationOutboxDispatcher) Close() {
	if d == nil {
		return
	}
	d.closeOnce.Do(func() {
		d.cancel()
		d.wg.Wait()
	})
}

func (d *NotificationOutboxDispatcher) runLoop() {
	d.cfgMu.RLock()
	interval := d.pollInterval
	d.cfgMu.RUnlock()
	if interval <= 0 {
		interval = defaultOutboxPollInterval
	}
	ticker := time.NewTicker(interval)
	defer ticker.Stop()

	for {
		select {
		case <-d.ctx.Done():
			return
		case <-d.wakeCh:
			d.tryAutoDispatch()
		case <-ticker.C:
			d.tryAutoDispatch()
		}
	}
}

func (d *NotificationOutboxDispatcher) tryAutoDispatch() {
	d.cfgMu.RLock()
	gate := d.shouldAutoDispatch
	nowFn := d.nowFn
	d.cfgMu.RUnlock()
	if gate != nil && !gate() {
		return
	}
	_, _ = d.ProcessDue(d.ctx, nowFn().UTC())
}

// ProcessDue executes one bounded batch of due pending/failed notification_outbox rows at now.
// It transitions rows to sent on success, failed with exponential backoff on transient error,
// and dead once attempts reaches maxAttempts (default 5).
func (d *NotificationOutboxDispatcher) ProcessDue(ctx context.Context, now time.Time) (int, error) {
	if d == nil || d.db == nil {
		return 0, nil
	}
	if err := ctx.Err(); err != nil {
		return 0, err
	}
	if now.IsZero() {
		now = time.Now().UTC()
	} else {
		now = now.UTC()
	}

	d.cfgMu.RLock()
	sender := d.sender
	backoffFn := d.backoffFn
	sendTimeout := d.sendTimeout
	maxAttempts := d.maxAttempts
	d.cfgMu.RUnlock()

	if sender == nil {
		return 0, nil
	}
	if backoffFn == nil {
		backoffFn = DefaultOutboxBackoff
	}
	if sendTimeout <= 0 {
		sendTimeout = defaultOutboxSendTimeout
	}
	if maxAttempts <= 0 {
		maxAttempts = OutboxMaxAttempts
	}

	d.procMu.Lock()
	defer d.procMu.Unlock()

	var due []NotificationOutboxModel
	if err := d.db.WithContext(ctx).
		Where("status IN ? AND next_attempt_at <= ?", []string{OutboxStatusPending, OutboxStatusFailed}, now).
		Order("next_attempt_at ASC, created_at ASC").
		Limit(outboxDispatchBatchSize).
		Find(&due).Error; err != nil {
		return 0, err
	}

	processed := 0
	for i := range due {
		if err := ctx.Err(); err != nil {
			return processed, err
		}
		rec := due[i]

		sendCtx, cancel := context.WithTimeout(ctx, sendTimeout)
		sendErr := sender(sendCtx, rec)
		cancel()

		// If the parent context was cancelled (e.g. server shutdown), abort without burning an attempt.
		if sendErr != nil && ctx.Err() != nil {
			return processed, ctx.Err()
		}

		nextAttempts := rec.Attempts + 1
		if sendErr == nil {
			if err := d.db.Model(&NotificationOutboxModel{}).
				Where("id = ? AND status IN ?", rec.ID, []string{OutboxStatusPending, OutboxStatusFailed}).
				Updates(map[string]any{
					"status":     OutboxStatusSent,
					"attempts":   nextAttempts,
					"last_error": "",
				}).Error; err != nil {
				return processed, err
			}
			processed++
			continue
		}

		scrubbedErr := apnsDeviceTokenPathRegex.ReplaceAllString(sendErr.Error(), "/3/device/[REDACTED]")
		redactedErr := proto.RedactPreview(scrubbedErr, 256)
		updates := map[string]any{
			"attempts":   nextAttempts,
			"last_error": redactedErr,
		}
		if nextAttempts >= maxAttempts {
			updates["status"] = OutboxStatusDead
		} else {
			updates["status"] = OutboxStatusFailed
			delay := backoffFn(nextAttempts)
			if delay < 0 {
				delay = 0
			}
			updates["next_attempt_at"] = now.Add(delay)
		}
		if err := d.db.Model(&NotificationOutboxModel{}).
			Where("id = ? AND status IN ?", rec.ID, []string{OutboxStatusPending, OutboxStatusFailed}).
			Updates(updates).Error; err != nil {
			return processed, err
		}
		processed++
	}

	return processed, nil
}
